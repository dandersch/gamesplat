// GPU culling and depth-key generation for Gaussian splats.

@cs cull_cs
struct CullGaussianData {
    float data[64];
};

struct UIntData {
    uint count;
};

struct CullProjectedSplatData {
    vec4 color_opacity; // rgb color, a opacity
    vec4 center_radius; // xy raster-space center, zw raster-space radius
    vec4 conic_depth;   // xyz inverse covariance, w NDC depth (positive view depth for GPS)
    vec4 covariance_det; // xyz screen-space covariance (a,b,c), w determinant
};

layout(binding = 0) uniform CullUBO {
    mat4 view;
    mat4 proj;
    vec2 viewport;
    int gaussian_count;
    int gaussian_first;
    float orthographic;
    float persp_focal;
    float ortho_focal;
    float clip_y_sign;
    float clip_z_01;
    int collect_stats;
    int sort_by_depth;
    int point_splatting;
    // Max SH degree to evaluate (0..3). Lower degrees skip the corresponding
    // sh_rest fetches and basis-term ALU in the cull shader.
    int sh_degree;
    // View-space distance beyond which splats fall back to SH degree 0 (DC
    // only). <= 0 disables distance LOD.
    float sh_lod_distance;
};

layout(binding = 1) uniform SplatEffectUBO {
    vec4 effect_center_radius; // xyz = scene center, w = scene radius
    vec4 effect_params;        // x = elapsed, y = duration, z = strength, w = active
    vec4 effect_color;         // rgb = tint, a = tint strength
};

layout(binding = 0) readonly buffer GaussianBuffer {
    CullGaussianData gaussian_data[];
};

layout(binding = 1) buffer OutputSplatIds {
    UIntData output_splat_ids[];
};

layout(binding = 2) buffer OutputDepthKeys {
    UIntData output_depth_keys[];
};

layout(binding = 3) buffer ProjectedSplats {
    CullProjectedSplatData projected_splats[];
};

layout(binding = 5) buffer SplatDiagnostics {
    UIntData splat_diagnostics[];
};

// Four signed bytes per uint, still in the asset's state/row/channel-major order.
layout(binding = 6) readonly buffer AnimationDeltas {
    UIntData animation_deltas[];
};
struct LayerWeight { float value; };
layout(binding = 7) readonly buffer LayerWeights {
    LayerWeight layer_weights[];
};

layout(binding = 2) uniform AnimationUBO {
    int animation_count;
    int animation_state_a;
    int animation_state_b;
    float animation_weight;
    vec4 animation_scales[12];
    int layer_count;
    int delta_stride;
    int rgb_layer_count; // -1 outside GSAnim 0.4; zero for motion alone
};

int current_layer = -1;

layout(local_size_x = 256, local_size_y = 1, local_size_z = 1) in;

uint positive_float_key(float v) {
    return floatBitsToUint(max(v, 0.0));
}

uint far_to_near_depth_key(float positive_view_depth) {
    // Radix sort is ascending. Flip positive float depth keys so farther
    // splats sort first for premultiplied back-to-front alpha blending.
    return 0xFFFFFFFFu - positive_float_key(positive_view_depth);
}

float hash11(float p) {
    return fract(sin(p * 127.1) * 43758.5453123);
}

vec3 hash31(float p) {
    return vec3(
        hash11(p + 1.0),
        hash11(p + 2.0),
        hash11(p + 3.0)
    ) * 2.0 - 1.0;
}

// Numerical fit to the dilogarithm Li2(x) for x in [0,1], matching the
// Gaussian Point Splatting reference. GPS uses 2*pi*sqrt(det(cov))*Li2(alpha)
// as the opacity-corrected expected point count for a projected Gaussian.
float dilog(float x) {
    float s = 1.0 - x;
    float y = (((((((-1.068681974 * x + 3.334685126) * x - 4.173996483) * x +
                    2.567860600) * x - 0.884150470) * x - 0.123550674) * x +
                    1.992765336) * x + 6.74195669e-05);
    y += (s > 0.0) ? (s * log(s)) : 0.0;
    return y;
}

float animation_coefficient(float base, uint row, int j, int state) {
    if (state == 0) return base;
    uint offset = (uint(state - 1) * uint(animation_count) + row) * uint(delta_stride) + uint(j);
    uint word = animation_deltas[offset / 4u].count;
    int q = int((word >> ((offset % 4u) * 8u)) & 255u);
    if (q >= 128) q -= 256;
    return base + float(q) * animation_scales[j / 4][j % 4];
}

vec4 fetch_vec4(uint splat_id, int k) {
    uint local_id = splat_id - uint(gaussian_first);
    int base = k * 4;
    vec4 value = vec4(
        gaussian_data[local_id].data[base + 0],
        gaussian_data[local_id].data[base + 1],
        gaussian_data[local_id].data[base + 2],
        gaussian_data[local_id].data[base + 3]
    );
    if (animation_count > 0 && rgb_layer_count < 0 && k >= 3 && (k == 3 || delta_stride == 48)) {
        for (int c = 0; c < 4; ++c) {
            int slot = base + c;
            if (slot == 15 || slot >= 61) continue; // GPU padding, not SH
            int j = slot < 15 ? slot - 12 : 3 + ((slot - 16) % 3) * 15 + (slot - 16) / 3;
            if (layer_count > 0) {
                if (current_layer < 0) { value[c] = 0.0; continue; }
                uint offset = (uint(current_layer) * uint(animation_count) + splat_id) * 48u + uint(j);
                vec2 pair = unpackHalf2x16(animation_deltas[offset / 2u].count);
                value[c] = pair[int(offset % 2u)];
                continue;
            }
            float a = animation_coefficient(value[c], splat_id, j, animation_state_a);
            if (animation_weight > 0.0) {
                float b = animation_coefficient(value[c], splat_id, j, animation_state_b);
                a = (1.0 - animation_weight) * a + animation_weight * b;
            }
            value[c] = a;
        }
    }
    return value;
}

void main() {
    uint local_idx = gl_GlobalInvocationID.x;
    if (local_idx >= uint(gaussian_count)) {
        return;
    }
    uint idx = local_idx + uint(gaussian_first);

    vec4 t0 = fetch_vec4(idx, 0);  // pos.xyz, opacity
    vec4 t1 = fetch_vec4(idx, 1);  // scale.xyz, signed pose index
    vec4 t2 = fetch_vec4(idx, 2);  // rot (w,x,y,z)
    vec4 t3 = fetch_vec4(idx, 3);  // dc.rgb, pad
    vec3 position = t0.xyz;
    float opacity = t0.w;
    vec3 scale = t1.xyz;
    vec4 rot = t2;
    vec3 dc = t3.xyz;

    // The frame buffer starts with weighted RGB scales, followed by poses.
    // Transform before the frustum test so previously hidden rows can enter.
    if (t1.w != 0.0) {
        int p = rgb_layer_count * 3 + (int(abs(t1.w)) - 1) * 10;
        vec3 center = vec3(layer_weights[p].value, layer_weights[p+1].value, layer_weights[p+2].value);
        vec4 q = vec4(layer_weights[p+3].value, layer_weights[p+4].value,
                      layer_weights[p+5].value, layer_weights[p+6].value);
        vec3 tail = vec3(layer_weights[p+7].value, layer_weights[p+8].value, layer_weights[p+9].value);
        if (t1.w < 0.0) {
            vec3 v = position - tail;
            position = center + v + 2.0 * cross(q.yzw, cross(q.yzw, v) + q.x * v);
            rot = vec4(q.x * rot.x - dot(q.yzw, rot.yzw),
                       q.x * rot.yzw + rot.x * q.yzw + cross(q.yzw, rot.yzw));
        } else {
            position = center;
            rot = q;
            scale = tail;
        }
    }

    float effect_wave = 0.0;
    if (effect_params.w > 0.5) {
        float duration = max(effect_params.y, 0.001);
        float progress = clamp(effect_params.x / duration, 0.0, 1.0);
        float scene_radius = max(effect_center_radius.w, 0.001);
        vec3 effect_center = effect_center_radius.xyz;

        vec3 to_splat = position - effect_center;
        vec3 jitter = hash31(float(idx)) * (scene_radius * 0.015);
        float dist = length(to_splat);
        float wave_radius = progress * scene_radius * 1.15;
        float band_width = scene_radius * 0.085;
        float band = (dist - wave_radius) / band_width;
        float wave = exp(-band * band);
        float attack = smoothstep(0.0, 0.08, progress);
        float release = 1.0 - smoothstep(0.82, 1.0, progress);
        effect_wave = wave * attack * release;

        vec3 dir = normalize(to_splat + jitter + vec3(0.0, scene_radius * 0.01, 0.0));
        float signed_ripple = sin(progress * 18.849556 + dist * 8.0 / scene_radius);
        position += dir * (effect_wave * effect_params.z * scene_radius);
        position += dir * (effect_wave * signed_ripple * 0.012 * scene_radius);
        scale *= 1.0 + effect_wave * 0.75;
        opacity *= 1.0 - effect_wave * 0.20;
    }

    vec4 p_view4 = view * vec4(position, 1.0);
    vec3 p_view = p_view4.xyz;

    bool visible = p_view.z <= -0.2;
    if (visible) {
        float inv_z = -1.0 / p_view.z;
        float ndc_x = (proj[0][0] * p_view.x) * inv_z * (1.0 - orthographic)
                    +  proj[0][0] * p_view.x * orthographic;
        float ndc_y = (proj[1][1] * p_view.y) * inv_z * (1.0 - orthographic)
                    +  proj[1][1] * p_view.y * orthographic;
        visible = abs(ndc_x) <= 1.3 && abs(ndc_y) <= 1.3;
    }

    // All consumers reject the sentinel before fetching projected data.
    output_splat_ids[idx].count = visible ? idx : 0xFFFFFFFFu;
    if (sort_by_depth != 0) {
        output_depth_keys[idx].count = visible ? far_to_near_depth_key(-p_view.z) : 0xFFFFFFFFu;
    }
    if (!visible) return;

    float qw = rot.x, qx = rot.y, qy = rot.z, qz = rot.w;
    mat3 R = mat3(
        1.0 - 2.0*(qy*qy + qz*qz),
        2.0*(qx*qy + qw*qz),
        2.0*(qx*qz - qw*qy),

        2.0*(qx*qy - qw*qz),
        1.0 - 2.0*(qx*qx + qz*qz),
        2.0*(qy*qz + qw*qx),

        2.0*(qx*qz + qw*qy),
        2.0*(qy*qz - qw*qx),
        1.0 - 2.0*(qx*qx + qy*qy)
    );
    mat3 S = mat3(
        scale.x, 0, 0,
        0, scale.y, 0,
        0, 0, scale.z
    );
    mat3 M = R * S;
    mat3 cov3d = M * transpose(M);

    float fx_p = persp_focal;
    float fy_p = persp_focal;
    float fx_o = ortho_focal;
    float fy_o = ortho_focal;

    float J00 = mix(fx_p / p_view.z,                 -fx_o, orthographic);
    float J11 = mix( fy_p / p_view.z,                -fy_o, orthographic);
    float J02 = mix(-fx_p * p_view.x / (p_view.z * p_view.z), 0.0, orthographic);
    float J12 = mix(-fy_p * p_view.y / (p_view.z * p_view.z), 0.0, orthographic);

    mat3 W = mat3(view);
    mat3 WcovW = W * cov3d * transpose(W);
    float a = J00*J00*WcovW[0][0] + 2.0*J00*J02*WcovW[0][2] + J02*J02*WcovW[2][2];
    float b = J00*J11*WcovW[0][1] + J00*J12*WcovW[0][2] + J02*J11*WcovW[1][2] + J02*J12*WcovW[2][2];
    float c = J11*J11*WcovW[1][1] + 2.0*J11*J12*WcovW[1][2] + J12*J12*WcovW[2][2];

    a += 0.3;
    c += 0.3;

    float det = a * c - b * b;
    if (det < 1e-6) det = 1e-6;
    vec3 conic = vec3(c / det, -b / det, a / det);

    vec2 persp_center = vec2(
        fx_p * p_view.x / p_view.z + viewport.x * 0.5,
        viewport.y * 0.5 + fy_p * p_view.y / p_view.z
    );
    vec2 ortho_center = vec2(
        -fx_o * p_view.x + viewport.x * 0.5,
        viewport.y * 0.5 - fy_o * p_view.y
    );
    vec2 center_px = mix(persp_center, ortho_center, orthographic);

    float y_flip = (1.0 - clip_y_sign) * 0.5;
    vec2 raster_center_px = vec2(center_px.x, mix(center_px.y, viewport.y - center_px.y, y_flip));
    vec3 raster_conic = vec3(conic.x, conic.y * clip_y_sign, conic.z);

    float radius_x = ceil(3.0 * sqrt(a));
    float radius_y = ceil(3.0 * sqrt(c));

    if (point_splatting != 0) {
        // GPS clamps the radial log argument to 1e-7, so every point lies
        // within 5.68 sigma. Allow six, plus the additional 0.3 variance in
        // expansion (6 * sqrt(0.3)) and half a pixel of rounding.
        vec2 reach = 2.0 * vec2(radius_x, radius_y) + 4.0;
        if (any(greaterThan(abs(raster_center_px - viewport * 0.5), viewport * 0.5 + reach))) {
            output_splat_ids[idx].count = 0xFFFFFFFFu;
            return;
        }
    }

    if (collect_stats != 0) {
        float quad_area = max(0.0, 4.0 * radius_x * radius_y);
        uint quad_area_px = uint(min(quad_area, 4294967295.0));
        atomicAdd(splat_diagnostics[0].count, (quad_area_px + 1023u) >> 10u);
        atomicMax(splat_diagnostics[1].count, quad_area_px);
        if (quad_area_px > 1024u) {
            atomicAdd(splat_diagnostics[2].count, 1u);
        }
        if (quad_area_px > 16384u) {
            atomicAdd(splat_diagnostics[3].count, 1u);
        }

        float gps_points = 6.28318530718 * sqrt(max(det, 0.0)) * dilog(clamp(opacity, 0.0, 1.0));
        uint gps_point_count = uint(min(ceil(gps_points), 4294967295.0));
        atomicAdd(splat_diagnostics[4].count, (gps_point_count + 1023u) >> 10u);
        atomicMax(splat_diagnostics[5].count, gps_point_count);
        if (gps_point_count > 1024u) {
            atomicAdd(splat_diagnostics[6].count, 1u);
        }
        if (gps_point_count > 16384u) {
            atomicAdd(splat_diagnostics[7].count, 1u);
        }
    }

    float ndc_z = (proj[2][2] * p_view.z + proj[3][2]) / (-p_view.z);
    ndc_z = mix(ndc_z, ndc_z * 0.5 + 0.5, clip_z_01);

    vec3 cam_pos_world = -transpose(W) * view[3].xyz;
    vec3 dir = normalize(position - cam_pos_world);

    const float SH_C0 = 0.28209479177387814;
    const float SH_C1 = 0.4886025119029199;
    const float SH_C2_0 =  1.0925484305920792;
    const float SH_C2_1 = -1.0925484305920792;
    const float SH_C2_2 =  0.31539156525252005;
    const float SH_C2_3 = -1.0925484305920792;
    const float SH_C2_4 =  0.5462742152960396;
    const float SH_C3_0 = -0.5900435899266435;
    const float SH_C3_1 =  2.890611442640554;
    const float SH_C3_2 = -0.4570457994644658;
    const float SH_C3_3 =  0.3731763325901154;
    const float SH_C3_4 = -0.4570457994644658;
    const float SH_C3_5 =  1.445305721320277;
    const float SH_C3_6 = -0.5900435899266435;

    float sh_flat[48];
    #define SH(k) vec3(sh_flat[(k)*3 + 0], sh_flat[(k)*3 + 1], sh_flat[(k)*3 + 2])

    // Bound SH evaluation by runtime degree (0..3) and optional view-distance
    // LOD. Far splats fall back to DC-only color, skipping 48 of 64 floats of
    // per-splat fetch and the full SH-basis ALU. This is the bandwidth-bound
    // path for large scenes.
    int eff_degree = sh_degree;
    if (sh_lod_distance > 0.0 && (-p_view.z) > sh_lod_distance) {
        eff_degree = 0;
    }

    vec3 color = vec3(0.0);
    for (int layer = 0; layer < max(layer_count, 1); ++layer) {
        current_layer = layer;
        if (layer_count > 0)
            dc = fetch_vec4(idx, 3).xyz;
        vec3 result = SH_C0 * dc;
        if (eff_degree >= 1) {
            float x = dir.x, y = dir.y, z = dir.z;
            // SH0..2 (3 vec4s -> sh_flat[0..11])
            for (int i = 0; i < 3; ++i) {
                vec4 tt = fetch_vec4(idx, 4 + i);
                sh_flat[i * 4 + 0] = tt.x;
                sh_flat[i * 4 + 1] = tt.y;
                sh_flat[i * 4 + 2] = tt.z;
                sh_flat[i * 4 + 3] = tt.w;
            }
            result += -SH_C1 * y * SH(0);
            result += SH_C1 * z * SH(1);
            result += -SH_C1 * x * SH(2);

            if (eff_degree >= 2) {
                float xx = x * x, yy = y * y, zz = z * z;
                float xy = x * y, yz = y * z, xz = z * x;
                // SH3..7 (vec4s 3..5 -> sh_flat[12..23])
                for (int i = 3; i < 6; ++i) {
                    vec4 tt = fetch_vec4(idx, 4 + i);
                    sh_flat[i * 4 + 0] = tt.x;
                    sh_flat[i * 4 + 1] = tt.y;
                    sh_flat[i * 4 + 2] = tt.z;
                    sh_flat[i * 4 + 3] = tt.w;
                }
                result += SH_C2_0 * xy * SH(3);
                result += SH_C2_1 * yz * SH(4);
                result += SH_C2_2 * (2.0 * zz - xx - yy) * SH(5);
                result += SH_C2_3 * xz * SH(6);
                result += SH_C2_4 * (xx - yy) * SH(7);

                if (eff_degree >= 3) {
                    // SH8..14 (vec4s 6..11 -> sh_flat[24..47])
                    for (int i = 6; i < 12; ++i) {
                        vec4 tt = fetch_vec4(idx, 4 + i);
                        sh_flat[i * 4 + 0] = tt.x;
                        sh_flat[i * 4 + 1] = tt.y;
                        sh_flat[i * 4 + 2] = tt.z;
                        sh_flat[i * 4 + 3] = tt.w;
                    }
                    result += SH_C3_0 * y * (3.0 * xx - yy) * SH(8);
                    result += SH_C3_1 * xy * z * SH(9);
                    result += SH_C3_2 * y * (4.0 * zz - xx - yy) * SH(10);
                    result += SH_C3_3 * z * (2.0 * zz - 3.0 * xx - 3.0 * yy) * SH(11);
                    result += SH_C3_4 * x * (4.0 * zz - xx - yy) * SH(12);
                    result += SH_C3_5 * z * (xx - yy) * SH(13);
                    result += SH_C3_6 * x * (xx - 3.0 * yy) * SH(14);
                }
            }
        }

        if (layer_count == 0)
            result += 0.5;
        for (int l = 0; l < rgb_layer_count; ++l) {
            uint word = animation_deltas[uint(l) * uint(animation_count) + idx].count;
            ivec3 rgb = ivec3(uvec3(word, word >> 8u, word >> 16u) & 255u);
            rgb = (rgb ^ 128) - 128;
            result += vec3(rgb) * vec3(layer_weights[3*l].value, layer_weights[3*l+1].value,
                                      layer_weights[3*l+2].value);
        }
        if (rgb_layer_count >= 0) result = clamp(result, 0.0, 1.0);
        vec3 weight = vec3(1.0);
        if (layer_count > 0)
            weight = vec3(layer_weights[layer * 3].value, layer_weights[layer * 3 + 1].value,
                          layer_weights[layer * 3 + 2].value);
        color += max(result, vec3(0.0)) * weight;
    }
    color += effect_color.rgb * (effect_wave * effect_color.a);

    projected_splats[idx].color_opacity = vec4(color, opacity);
    projected_splats[idx].center_radius = vec4(raster_center_px, radius_x, radius_y);
    // GPS orders points directly, without a hardware depth buffer. Preserve
    // view-space precision even for distant splats and orthographic views.
    projected_splats[idx].conic_depth = vec4(raster_conic, point_splatting != 0 ? -p_view.z : ndc_z);
    projected_splats[idx].covariance_det = vec4(a, b * clip_y_sign, c, det);
}
@end

@program cull cull_cs

@cs cull_reset_cs
struct ResetUIntData {
    uint count;
};

layout(binding = 0) buffer ResetSplatDiagnostics {
    ResetUIntData splat_diagnostics[];
};

layout(local_size_x = 32) in;

void main() {
    uint idx = gl_GlobalInvocationID.x;
    if (idx < 8u) splat_diagnostics[idx].count = 0u;
}
@end

@program cull_reset cull_reset_cs
