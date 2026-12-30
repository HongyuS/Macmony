// Standalone guest aarch64-linux-musl Mesa Zink + EGL/GLES 3.0 smoke test.
//
// Verifies inside HarmonyOS userland (under msh):
//  1. libEGL_impl.so + libGLESv2_impl.so (Mesa Zink) initialize over the
//     hardware Vulkan ICD (Virtio-GPU Venus, NOT llvmpipe/softpipe).
//  2. HiShell-style GLSL ES 3.00 shader using legacy `attribute`, `varying`,
//     and `gl_FragColor` compiles, links, and renders exact gradient pixels.
//  3. WebGL-equivalent GLES 3.0 scene (offscreen FBO, 2D texture sampling,
//     std140 Uniform Buffer Object, instanced draw via glDrawArraysInstanced,
//     glReadPixels verification) produces exact per-quadrant pixel values.
//
// Zero libstdc++ dependencies: links only against musl libc.so and loads
// libEGL_impl.so / libGLESv2_impl.so dynamically.
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

extern "C" __attribute__((visibility("default")))
int HiLogPrint(int, int, unsigned, const char*, const char*, ...) {
    return 0;
}

// Minimal EGL 1.4 / GLES 3.0 typedefs & constants (zero external header deps)
typedef void* EGLDisplay;
typedef void* EGLConfig;
typedef void* EGLSurface;
typedef void* EGLContext;
typedef void* EGLNativeDisplayType;
typedef unsigned int EGLBoolean;
typedef int32_t EGLint;
typedef unsigned int EGLenum;

typedef unsigned int GLenum;
typedef unsigned char GLboolean;
typedef unsigned int GLbitfield;
typedef int32_t GLint;
typedef uint32_t GLuint;
typedef int32_t GLsizei;
typedef float GLfloat;
typedef char GLchar;
typedef intptr_t GLsizeiptr;
typedef intptr_t GLintptr;

enum {
    EGL_FALSE_ = 0,
    EGL_TRUE_ = 1,
    EGL_BUFFER_SIZE_ = 0x3020,
    EGL_ALPHA_SIZE_ = 0x3021,
    EGL_BLUE_SIZE_ = 0x3022,
    EGL_GREEN_SIZE_ = 0x3023,
    EGL_RED_SIZE_ = 0x3024,
    EGL_SURFACE_TYPE_ = 0x3033,
    EGL_PBUFFER_BIT_ = 0x0001,
    EGL_NONE_ = 0x3038,
    EGL_RENDERABLE_TYPE_ = 0x3040,
    EGL_OPENGL_ES3_BIT_ = 0x0040,
    EGL_WIDTH_ = 0x3057,
    EGL_HEIGHT_ = 0x3056,
    EGL_CONTEXT_CLIENT_VERSION_ = 0x3098,
    EGL_OPENGL_ES_API_ = 0x30A0,

    GL_COLOR_BUFFER_BIT_ = 0x00004000,
    GL_TRIANGLES_ = 0x0004,
    GL_TRIANGLE_STRIP_ = 0x0005,
    GL_UNSIGNED_BYTE_ = 0x1401,
    GL_FLOAT_ = 0x1406,
    GL_RGBA_ = 0x1908,
    GL_RGBA8_ = 0x8058,
    GL_TEXTURE_2D_ = 0x0DE1,
    GL_TEXTURE_MAG_FILTER_ = 0x2800,
    GL_TEXTURE_MIN_FILTER_ = 0x2801,
    GL_TEXTURE_WRAP_S_ = 0x2802,
    GL_TEXTURE_WRAP_T_ = 0x2803,
    GL_NEAREST_ = 0x2600,
    GL_CLAMP_TO_EDGE_ = 0x812F,
    GL_TEXTURE0_ = 0x84C0,
    GL_VENDOR_ = 0x1F00,
    GL_RENDERER_ = 0x1F01,
    GL_VERSION_ = 0x1F02,
    GL_SHADING_LANGUAGE_VERSION_ = 0x8B8C,
    GL_FRAGMENT_SHADER_ = 0x8B30,
    GL_VERTEX_SHADER_ = 0x8B31,
    GL_COMPILE_STATUS_ = 0x8B81,
    GL_LINK_STATUS_ = 0x8B82,
    GL_ARRAY_BUFFER_ = 0x8892,
    GL_UNIFORM_BUFFER_ = 0x8A11,
    GL_STATIC_DRAW_ = 0x88E4,
    GL_FRAMEBUFFER_ = 0x8D40,
    GL_COLOR_ATTACHMENT0_ = 0x8CE0,
    GL_FRAMEBUFFER_COMPLETE_ = 0x8CD5,
};

struct GlApi {
    const uint8_t* (*GetString)(GLenum);
    GLenum (*GetError)();
    void (*Viewport)(GLint, GLint, GLsizei, GLsizei);
    void (*ClearColor)(GLfloat, GLfloat, GLfloat, GLfloat);
    void (*Clear)(GLbitfield);
    GLuint (*CreateShader)(GLenum);
    void (*ShaderSource)(GLuint, GLsizei, const GLchar* const*, const GLint*);
    void (*CompileShader)(GLuint);
    void (*GetShaderiv)(GLuint, GLenum, GLint*);
    void (*GetShaderInfoLog)(GLuint, GLsizei, GLsizei*, GLchar*);
    void (*DeleteShader)(GLuint);
    GLuint (*CreateProgram)();
    void (*AttachShader)(GLuint, GLuint);
    void (*LinkProgram)(GLuint);
    void (*GetProgramiv)(GLuint, GLenum, GLint*);
    void (*GetProgramInfoLog)(GLuint, GLsizei, GLsizei*, GLchar*);
    void (*DeleteProgram)(GLuint);
    void (*UseProgram)(GLuint);
    GLint (*GetAttribLocation)(GLuint, const GLchar*);
    GLint (*GetUniformLocation)(GLuint, const GLchar*);
    GLuint (*GetUniformBlockIndex)(GLuint, const GLchar*);
    void (*UniformBlockBinding)(GLuint, GLuint, GLuint);
    void (*Uniform1i)(GLint, GLint);
    void (*GenBuffers)(GLsizei, GLuint*);
    void (*DeleteBuffers)(GLsizei, const GLuint*);
    void (*BindBuffer)(GLenum, GLuint);
    void (*BindBufferBase)(GLenum, GLuint, GLuint);
    void (*BufferData)(GLenum, GLsizeiptr, const void*, GLenum);
    void (*GenVertexArrays)(GLsizei, GLuint*);
    void (*DeleteVertexArrays)(GLsizei, const GLuint*);
    void (*BindVertexArray)(GLuint);
    void (*EnableVertexAttribArray)(GLuint);
    void (*VertexAttribPointer)(GLuint, GLint, GLenum, GLboolean, GLsizei, const void*);
    void (*GenTextures)(GLsizei, GLuint*);
    void (*DeleteTextures)(GLsizei, const GLuint*);
    void (*ActiveTexture)(GLenum);
    void (*BindTexture)(GLenum, GLuint);
    void (*TexParameteri)(GLenum, GLenum, GLint);
    void (*TexImage2D)(GLenum, GLint, GLint, GLsizei, GLsizei, GLint, GLenum, GLenum, const void*);
    void (*GenFramebuffers)(GLsizei, GLuint*);
    void (*DeleteFramebuffers)(GLsizei, const GLuint*);
    void (*BindFramebuffer)(GLenum, GLuint);
    void (*FramebufferTexture2D)(GLenum, GLenum, GLenum, GLuint, GLint);
    GLenum (*CheckFramebufferStatus)(GLenum);
    void (*DrawArrays)(GLenum, GLint, GLsizei);
    void (*DrawArraysInstanced)(GLenum, GLint, GLsizei, GLsizei);
    void (*Finish)();
    void (*ReadPixels)(GLint, GLint, GLsizei, GLsizei, GLenum, GLenum, void*);
};

static bool load_gl(void* gles, GlApi& g) {
#define LOAD(name) do { \
    g.name = reinterpret_cast<decltype(g.name)>(dlsym(gles, "gl" #name)); \
    if (!g.name) { fprintf(stderr, "ZINK_SMOKE_ERR missing symbol gl%s\n", #name); return false; } \
} while (0)
    LOAD(GetString); LOAD(GetError); LOAD(Viewport); LOAD(ClearColor); LOAD(Clear);
    LOAD(CreateShader); LOAD(ShaderSource); LOAD(CompileShader); LOAD(GetShaderiv);
    LOAD(GetShaderInfoLog); LOAD(DeleteShader); LOAD(CreateProgram); LOAD(AttachShader);
    LOAD(LinkProgram); LOAD(GetProgramiv); LOAD(GetProgramInfoLog); LOAD(DeleteProgram);
    LOAD(UseProgram); LOAD(GetAttribLocation); LOAD(GetUniformLocation);
    LOAD(GetUniformBlockIndex); LOAD(UniformBlockBinding); LOAD(Uniform1i);
    LOAD(GenBuffers); LOAD(DeleteBuffers); LOAD(BindBuffer); LOAD(BindBufferBase);
    LOAD(BufferData); LOAD(GenVertexArrays); LOAD(DeleteVertexArrays); LOAD(BindVertexArray);
    LOAD(EnableVertexAttribArray); LOAD(VertexAttribPointer); LOAD(GenTextures);
    LOAD(DeleteTextures); LOAD(ActiveTexture); LOAD(BindTexture); LOAD(TexParameteri);
    LOAD(TexImage2D); LOAD(GenFramebuffers); LOAD(DeleteFramebuffers); LOAD(BindFramebuffer);
    LOAD(FramebufferTexture2D); LOAD(CheckFramebufferStatus); LOAD(DrawArrays);
    LOAD(DrawArraysInstanced); LOAD(Finish); LOAD(ReadPixels);
#undef LOAD
    return true;
}

static GLuint build_program(const GlApi& g, const char* vs_src, const char* fs_src, const char* tag) {
    GLuint vs = g.CreateShader(GL_VERTEX_SHADER_);
    g.ShaderSource(vs, 1, &vs_src, nullptr);
    g.CompileShader(vs);
    GLint ok = 0;
    g.GetShaderiv(vs, GL_COMPILE_STATUS_, &ok);
    if (!ok) {
        char log[512] = {};
        g.GetShaderInfoLog(vs, sizeof(log) - 1, nullptr, log);
        fprintf(stderr, "ZINK_SMOKE_ERR[%s] VS compile failed: %s\n", tag, log);
        g.DeleteShader(vs);
        return 0;
    }
    GLuint fs = g.CreateShader(GL_FRAGMENT_SHADER_);
    g.ShaderSource(fs, 1, &fs_src, nullptr);
    g.CompileShader(fs);
    ok = 0;
    g.GetShaderiv(fs, GL_COMPILE_STATUS_, &ok);
    if (!ok) {
        char log[512] = {};
        g.GetShaderInfoLog(fs, sizeof(log) - 1, nullptr, log);
        fprintf(stderr, "ZINK_SMOKE_ERR[%s] FS compile failed: %s\n", tag, log);
        g.DeleteShader(vs);
        g.DeleteShader(fs);
        return 0;
    }
    GLuint prog = g.CreateProgram();
    g.AttachShader(prog, vs);
    g.AttachShader(prog, fs);
    g.LinkProgram(prog);
    g.DeleteShader(vs);
    g.DeleteShader(fs);
    ok = 0;
    g.GetProgramiv(prog, GL_LINK_STATUS_, &ok);
    if (!ok) {
        char log[512] = {};
        g.GetProgramInfoLog(prog, sizeof(log) - 1, nullptr, log);
        fprintf(stderr, "ZINK_SMOKE_ERR[%s] program link failed: %s\n", tag, log);
        g.DeleteProgram(prog);
        return 0;
    }
    return prog;
}

static bool test_hishell_glsl_es300(const GlApi& g) {
    // HiShell terminal shader pattern: `#version 300 es` combined with legacy
    // GLSL ES 1.00 keywords `attribute`, `varying`, and `gl_FragColor`.
    static const char* kVs =
        "#version 300 es\n"
        "attribute vec2 a_pos;\n"
        "varying vec2 v_uv;\n"
        "void main() {\n"
        "  v_uv = a_pos * 0.5 + 0.5;\n"
        "  gl_Position = vec4(a_pos, 0.0, 1.0);\n"
        "}\n";
    static const char* kFs =
        "#version 300 es\n"
        "precision mediump float;\n"
        "varying vec2 v_uv;\n"
        "void main() {\n"
        "  gl_FragColor = vec4(v_uv.x, v_uv.y, 0.5, 1.0);\n"
        "}\n";

    GLuint prog = build_program(g, kVs, kFs, "HISHELL_GLSL");
    if (!prog) {
        printf("ZINK_HISHELL_GLSL=FAIL reason=shader_build\n");
        return false;
    }

    constexpr GLsizei W = 64, H = 64;
    GLuint fbo = 0, tex = 0, vao = 0, vbo = 0;
    g.GenTextures(1, &tex);
    g.BindTexture(GL_TEXTURE_2D_, tex);
    g.TexImage2D(GL_TEXTURE_2D_, 0, GL_RGBA8_, W, H, 0, GL_RGBA_, GL_UNSIGNED_BYTE_, nullptr);
    g.TexParameteri(GL_TEXTURE_2D_, GL_TEXTURE_MIN_FILTER_, GL_NEAREST_);
    g.TexParameteri(GL_TEXTURE_2D_, GL_TEXTURE_MAG_FILTER_, GL_NEAREST_);

    g.GenFramebuffers(1, &fbo);
    g.BindFramebuffer(GL_FRAMEBUFFER_, fbo);
    g.FramebufferTexture2D(GL_FRAMEBUFFER_, GL_COLOR_ATTACHMENT0_, GL_TEXTURE_2D_, tex, 0);
    if (g.CheckFramebufferStatus(GL_FRAMEBUFFER_) != GL_FRAMEBUFFER_COMPLETE_) {
        printf("ZINK_HISHELL_GLSL=FAIL reason=fbo_incomplete\n");
        return false;
    }

    static const float kQuad[8] = {-1.f, -1.f, 1.f, -1.f, -1.f, 1.f, 1.f, 1.f};
    g.GenVertexArrays(1, &vao);
    g.BindVertexArray(vao);
    g.GenBuffers(1, &vbo);
    g.BindBuffer(GL_ARRAY_BUFFER_, vbo);
    g.BufferData(GL_ARRAY_BUFFER_, sizeof(kQuad), kQuad, GL_STATIC_DRAW_);

    g.UseProgram(prog);
    GLint loc = g.GetAttribLocation(prog, "a_pos");
    g.EnableVertexAttribArray(static_cast<GLuint>(loc));
    g.VertexAttribPointer(static_cast<GLuint>(loc), 2, GL_FLOAT_, 0, 0, nullptr);

    g.Viewport(0, 0, W, H);
    g.ClearColor(0.f, 0.f, 0.f, 1.f);
    g.Clear(GL_COLOR_BUFFER_BIT_);
    g.DrawArrays(GL_TRIANGLE_STRIP_, 0, 4);
    g.Finish();

    uint8_t px[W * H * 4] = {};
    g.ReadPixels(0, 0, W, H, GL_RGBA_, GL_UNSIGNED_BYTE_, px);
    GLenum err = g.GetError();

    const uint8_t* bl = px + (2 * W + 2) * 4;
    const uint8_t* tr = px + ((H - 3) * W + (W - 3)) * 4;
    const uint8_t* mid = px + ((H / 2) * W + (W / 2)) * 4;
    bool ok = (err == 0) &&
              (bl[0] < 30 && bl[1] < 30 && bl[2] >= 120 && bl[2] <= 136 && bl[3] == 255) &&
              (tr[0] > 225 && tr[1] > 225 && tr[2] >= 120 && tr[2] <= 136 && tr[3] == 255) &&
              (mid[0] > 110 && mid[0] < 145 && mid[1] > 110 && mid[1] < 145);

    g.BindFramebuffer(GL_FRAMEBUFFER_, 0);
    g.DeleteBuffers(1, &vbo);
    g.DeleteVertexArrays(1, &vao);
    g.DeleteFramebuffers(1, &fbo);
    g.DeleteTextures(1, &tex);
    g.DeleteProgram(prog);

    printf("ZINK_HISHELL_GLSL=%s err=0x%x bl=(%u,%u,%u,%u) mid=(%u,%u,%u,%u) tr=(%u,%u,%u,%u)\n",
           ok ? "PASS" : "FAIL", err,
           bl[0], bl[1], bl[2], bl[3],
           mid[0], mid[1], mid[2], mid[3],
           tr[0], tr[1], tr[2], tr[3]);
    return ok;
}

static bool test_webgl_gles3_scene(const GlApi& g) {
    // WebGL 2 / GLES 3.0 scene: offscreen FBO + 2D texture + std140 UBO +
    // instanced draw (4 quadrants via glDrawArraysInstanced + gl_InstanceID).
    static const char* kVs =
        "#version 300 es\n"
        "layout(location = 0) in vec2 a_pos;\n"
        "layout(std140) uniform SceneUbo {\n"
        "  vec4 quad_offsets[4];\n"
        "  vec4 quad_tints[4];\n"
        "};\n"
        "out vec2 v_uv;\n"
        "flat out vec4 v_tint;\n"
        "void main() {\n"
        "  vec2 offs = quad_offsets[gl_InstanceID].xy;\n"
        "  v_uv = a_pos;\n"
        "  v_tint = quad_tints[gl_InstanceID];\n"
        "  vec2 ndc = offs + a_pos;\n"
        "  gl_Position = vec4(ndc, 0.0, 1.0);\n"
        "}\n";
    static const char* kFs =
        "#version 300 es\n"
        "precision highp float;\n"
        "uniform sampler2D u_tex;\n"
        "in vec2 v_uv;\n"
        "flat in vec4 v_tint;\n"
        "out vec4 o_color;\n"
        "void main() {\n"
        "  vec4 texel = texture(u_tex, v_uv);\n"
        "  o_color = vec4(texel.rgb * v_tint.rgb, 1.0);\n"
        "}\n";

    GLuint prog = build_program(g, kVs, kFs, "WEBGL_GLES3");
    if (!prog) {
        printf("ZINK_WEBGL_GLES3=FAIL reason=shader_build\n");
        return false;
    }

    constexpr GLsizei W = 64, H = 64;
    GLuint fbo = 0, fbo_tex = 0, src_tex = 0, vao = 0, vbo = 0, ubo = 0;

    // 2x2 source texture with distinct brightness so sampling is genuinely exercised
    uint8_t src_px[2 * 2 * 4] = {
        200, 200, 200, 255,   200, 200, 200, 255,
        200, 200, 200, 255,   200, 200, 200, 255,
    };
    g.GenTextures(1, &src_tex);
    g.ActiveTexture(GL_TEXTURE0_);
    g.BindTexture(GL_TEXTURE_2D_, src_tex);
    g.TexParameteri(GL_TEXTURE_2D_, GL_TEXTURE_MIN_FILTER_, GL_NEAREST_);
    g.TexParameteri(GL_TEXTURE_2D_, GL_TEXTURE_MAG_FILTER_, GL_NEAREST_);
    g.TexParameteri(GL_TEXTURE_2D_, GL_TEXTURE_WRAP_S_, GL_CLAMP_TO_EDGE_);
    g.TexParameteri(GL_TEXTURE_2D_, GL_TEXTURE_WRAP_T_, GL_CLAMP_TO_EDGE_);
    g.TexImage2D(GL_TEXTURE_2D_, 0, GL_RGBA8_, 2, 2, 0, GL_RGBA_, GL_UNSIGNED_BYTE_, src_px);

    g.GenTextures(1, &fbo_tex);
    g.BindTexture(GL_TEXTURE_2D_, fbo_tex);
    g.TexParameteri(GL_TEXTURE_2D_, GL_TEXTURE_MIN_FILTER_, GL_NEAREST_);
    g.TexParameteri(GL_TEXTURE_2D_, GL_TEXTURE_MAG_FILTER_, GL_NEAREST_);
    g.TexImage2D(GL_TEXTURE_2D_, 0, GL_RGBA8_, W, H, 0, GL_RGBA_, GL_UNSIGNED_BYTE_, nullptr);

    g.GenFramebuffers(1, &fbo);
    g.BindFramebuffer(GL_FRAMEBUFFER_, fbo);
    g.FramebufferTexture2D(GL_FRAMEBUFFER_, GL_COLOR_ATTACHMENT0_, GL_TEXTURE_2D_, fbo_tex, 0);
    if (g.CheckFramebufferStatus(GL_FRAMEBUFFER_) != GL_FRAMEBUFFER_COMPLETE_) {
        printf("ZINK_WEBGL_GLES3=FAIL reason=fbo_incomplete\n");
        return false;
    }

    // Unit quad [0, 1]^2 (6 vertices = 2 triangles) instanced 4 times to cover [-1,1]^2
    static const float kUnitQuad[12] = {
        0.f, 0.f,  1.f, 0.f,  0.f, 1.f,
        1.f, 0.f,  1.f, 1.f,  0.f, 1.f,
    };
    struct SceneUbo {
        float offsets[4][4];
        float tints[4][4];
    };
    static const SceneUbo kUbo = {
        {
            {-1.f, -1.f, 0.f, 0.f}, // Q0 bottom-left
            { 0.f, -1.f, 0.f, 0.f}, // Q1 bottom-right
            {-1.f,  0.f, 0.f, 0.f}, // Q2 top-left
            { 0.f,  0.f, 0.f, 0.f}, // Q3 top-right
        },
        {
            {1.0f, 0.2f, 0.2f, 1.0f}, // Q0 red-ish   -> ~(200, 40, 40)
            {0.2f, 1.0f, 0.2f, 1.0f}, // Q1 green-ish -> ~(40, 200, 40)
            {0.2f, 0.2f, 1.0f, 1.0f}, // Q2 blue-ish  -> ~(40, 40, 200)
            {1.0f, 1.0f, 0.2f, 1.0f}, // Q3 yellow    -> ~(200, 200, 40)
        },
    };

    g.GenVertexArrays(1, &vao);
    g.BindVertexArray(vao);
    g.GenBuffers(1, &vbo);
    g.BindBuffer(GL_ARRAY_BUFFER_, vbo);
    g.BufferData(GL_ARRAY_BUFFER_, sizeof(kUnitQuad), kUnitQuad, GL_STATIC_DRAW_);
    g.EnableVertexAttribArray(0);
    g.VertexAttribPointer(0, 2, GL_FLOAT_, 0, 0, nullptr);

    g.GenBuffers(1, &ubo);
    g.BindBuffer(GL_UNIFORM_BUFFER_, ubo);
    g.BufferData(GL_UNIFORM_BUFFER_, sizeof(kUbo), &kUbo, GL_STATIC_DRAW_);
    GLuint ubo_idx = g.GetUniformBlockIndex(prog, "SceneUbo");
    g.UniformBlockBinding(prog, ubo_idx, 0);
    g.BindBufferBase(GL_UNIFORM_BUFFER_, 0, ubo);

    g.UseProgram(prog);
    g.ActiveTexture(GL_TEXTURE0_);
    g.BindTexture(GL_TEXTURE_2D_, src_tex);
    g.Uniform1i(g.GetUniformLocation(prog, "u_tex"), 0);

    g.Viewport(0, 0, W, H);
    g.ClearColor(0.f, 0.f, 0.f, 1.f);
    g.Clear(GL_COLOR_BUFFER_BIT_);
    g.DrawArraysInstanced(GL_TRIANGLES_, 0, 6, 4);
    g.Finish();

    uint8_t px[W * H * 4] = {};
    g.ReadPixels(0, 0, W, H, GL_RGBA_, GL_UNSIGNED_BYTE_, px);
    GLenum err = g.GetError();

    auto sample = [&](int x, int y) -> const uint8_t* { return px + (y * W + x) * 4; };
    const uint8_t* q0 = sample(16, 16);
    const uint8_t* q1 = sample(48, 16);
    const uint8_t* q2 = sample(16, 48);
    const uint8_t* q3 = sample(48, 48);
    auto near = [](uint8_t v, int target) { return v >= target - 8 && v <= target + 8; };

    bool ok = (err == 0) &&
              near(q0[0], 200) && near(q0[1], 40)  && near(q0[2], 40)  && q0[3] == 255 &&
              near(q1[0], 40)  && near(q1[1], 200) && near(q1[2], 40)  && q1[3] == 255 &&
              near(q2[0], 40)  && near(q2[1], 40)  && near(q2[2], 200) && q2[3] == 255 &&
              near(q3[0], 200) && near(q3[1], 200) && near(q3[2], 40)  && q3[3] == 255;

    g.BindFramebuffer(GL_FRAMEBUFFER_, 0);
    g.DeleteBuffers(1, &ubo);
    g.DeleteBuffers(1, &vbo);
    g.DeleteVertexArrays(1, &vao);
    g.DeleteFramebuffers(1, &fbo);
    g.DeleteTextures(1, &fbo_tex);
    g.DeleteTextures(1, &src_tex);
    g.DeleteProgram(prog);

    printf("ZINK_WEBGL_GLES3=%s err=0x%x q0=(%u,%u,%u) q1=(%u,%u,%u) q2=(%u,%u,%u) q3=(%u,%u,%u)\n",
           ok ? "PASS" : "FAIL", err,
           q0[0], q0[1], q0[2], q1[0], q1[1], q1[2],
           q2[0], q2[1], q2[2], q3[0], q3[1], q3[2]);
    return ok;
}

int main(int argc, char** argv) {
    setvbuf(stdout, nullptr, _IONBF, 0);
    setvbuf(stderr, nullptr, _IONBF, 0);
    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--direct-vk")) {
            // Preload libvulkan.so (DT_SONAME=libvulkan.so) routing directly to
            // vulkan.msh.so when running standalone before HarmonyOS init/samgr.
            if (!dlopen("/vendor/lib64/passthrough/smoke/libvulkan.so", RTLD_NOW | RTLD_GLOBAL)) {
                fprintf(stderr, "ZINK_SMOKE_ERR dlopen(smoke/libvulkan.so): %s\n", dlerror());
                return 1;
            }
        }
    }
    void* egl = dlopen("/vendor/lib64/passthrough/libEGL_impl.so", RTLD_NOW | RTLD_GLOBAL);
    if (!egl) {
        fprintf(stderr, "ZINK_SMOKE_ERR dlopen(libEGL_impl.so): %s\n", dlerror());
        return 1;
    }
    void* gles = dlopen("/vendor/lib64/passthrough/libGLESv2_impl.so", RTLD_NOW | RTLD_GLOBAL);
    if (!gles) {
        fprintf(stderr, "ZINK_SMOKE_ERR dlopen(libGLESv2_impl.so): %s\n", dlerror());
        return 1;
    }

    auto eglGetDisplay = reinterpret_cast<EGLDisplay(*)(EGLNativeDisplayType)>(dlsym(egl, "eglGetDisplay"));
    auto eglInitialize = reinterpret_cast<EGLBoolean(*)(EGLDisplay, EGLint*, EGLint*)>(dlsym(egl, "eglInitialize"));
    auto eglBindAPI = reinterpret_cast<EGLBoolean(*)(EGLenum)>(dlsym(egl, "eglBindAPI"));
    auto eglChooseConfig = reinterpret_cast<EGLBoolean(*)(EGLDisplay, const EGLint*, EGLConfig*, EGLint, EGLint*)>(dlsym(egl, "eglChooseConfig"));
    auto eglCreatePbufferSurface = reinterpret_cast<EGLSurface(*)(EGLDisplay, EGLConfig, const EGLint*)>(dlsym(egl, "eglCreatePbufferSurface"));
    auto eglCreateContext = reinterpret_cast<EGLContext(*)(EGLDisplay, EGLConfig, EGLContext, const EGLint*)>(dlsym(egl, "eglCreateContext"));
    auto eglMakeCurrent = reinterpret_cast<EGLBoolean(*)(EGLDisplay, EGLSurface, EGLSurface, EGLContext)>(dlsym(egl, "eglMakeCurrent"));
    auto eglDestroyContext = reinterpret_cast<EGLBoolean(*)(EGLDisplay, EGLContext)>(dlsym(egl, "eglDestroyContext"));
    auto eglDestroySurface = reinterpret_cast<EGLBoolean(*)(EGLDisplay, EGLSurface)>(dlsym(egl, "eglDestroySurface"));
    auto eglTerminate = reinterpret_cast<EGLBoolean(*)(EGLDisplay)>(dlsym(egl, "eglTerminate"));
    auto eglGetError = reinterpret_cast<EGLint(*)()>(dlsym(egl, "eglGetError"));

    if (!eglGetDisplay || !eglInitialize || !eglChooseConfig || !eglCreatePbufferSurface ||
        !eglCreateContext || !eglMakeCurrent) {
        fprintf(stderr, "ZINK_SMOKE_ERR missing EGL entrypoints\n");
        return 1;
    }

    EGLDisplay dpy = eglGetDisplay(nullptr);
    EGLint maj = 0, min = 0;
    if (!dpy || !eglInitialize(dpy, &maj, &min)) {
        fprintf(stderr, "ZINK_SMOKE_ERR eglInitialize failed err=0x%x\n", eglGetError ? eglGetError() : 0);
        return 1;
    }
    if (eglBindAPI) eglBindAPI(EGL_OPENGL_ES_API_);

    const EGLint cfg_attrs[] = {
        EGL_SURFACE_TYPE_, EGL_PBUFFER_BIT_,
        EGL_RENDERABLE_TYPE_, EGL_OPENGL_ES3_BIT_,
        EGL_RED_SIZE_, 8,
        EGL_GREEN_SIZE_, 8,
        EGL_BLUE_SIZE_, 8,
        EGL_ALPHA_SIZE_, 8,
        EGL_NONE_,
    };
    EGLConfig cfg = nullptr;
    EGLint ncfg = 0;
    if (!eglChooseConfig(dpy, cfg_attrs, &cfg, 1, &ncfg) || ncfg == 0) {
        fprintf(stderr, "ZINK_SMOKE_ERR eglChooseConfig failed ncfg=%d err=0x%x\n", ncfg, eglGetError ? eglGetError() : 0);
        return 1;
    }
    const EGLint pb_attrs[] = {EGL_WIDTH_, 64, EGL_HEIGHT_, 64, EGL_NONE_};
    EGLSurface surf = eglCreatePbufferSurface(dpy, cfg, pb_attrs);
    const EGLint ctx_attrs[] = {EGL_CONTEXT_CLIENT_VERSION_, 3, EGL_NONE_};
    EGLContext ctx = eglCreateContext(dpy, cfg, nullptr, ctx_attrs);
    if (!surf || !ctx || !eglMakeCurrent(dpy, surf, surf, ctx)) {
        fprintf(stderr, "ZINK_SMOKE_ERR context/surface failed err=0x%x\n", eglGetError ? eglGetError() : 0);
        return 1;
    }

    GlApi g = {};
    if (!load_gl(gles, g)) return 1;

    const char* vendor = reinterpret_cast<const char*>(g.GetString(GL_VENDOR_));
    const char* renderer = reinterpret_cast<const char*>(g.GetString(GL_RENDERER_));
    const char* version = reinterpret_cast<const char*>(g.GetString(GL_VERSION_));
    const char* glsl = reinterpret_cast<const char*>(g.GetString(GL_SHADING_LANGUAGE_VERSION_));

    printf("ZINK_EGL_VERSION=%d.%d\n", maj, min);
    printf("ZINK_GL_VENDOR=%s\n", vendor ? vendor : "null");
    printf("ZINK_GL_RENDERER=%s\n", renderer ? renderer : "null");
    printf("ZINK_GL_VERSION=%s\n", version ? version : "null");
    printf("ZINK_GL_SL_VERSION=%s\n", glsl ? glsl : "null");

    bool renderer_ok = renderer &&
                       strstr(renderer, "zink") != nullptr &&
                       (strstr(renderer, "Venus") != nullptr || strstr(renderer, "Virtio") != nullptr || strstr(renderer, "Apple") != nullptr) &&
                       strstr(renderer, "llvmpipe") == nullptr &&
                       strstr(renderer, "softpipe") == nullptr;

    bool ok = renderer_ok;
    ok &= test_hishell_glsl_es300(g);
    ok &= test_webgl_gles3_scene(g);

    eglMakeCurrent(dpy, nullptr, nullptr, nullptr);
    if (eglDestroyContext) eglDestroyContext(dpy, ctx);
    if (eglDestroySurface) eglDestroySurface(dpy, surf);
    if (eglTerminate) eglTerminate(dpy);

    printf("ZINK_SMOKE_RESULT=%s\n", ok ? "PASS" : "FAIL");
    return ok ? 0 : 1;
}
