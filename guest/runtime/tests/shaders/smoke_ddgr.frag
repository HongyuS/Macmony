#version 450
layout(input_attachment_index = 0, set = 0, binding = 0) uniform subpassInput uPrev;
layout(location = 0) out vec4 outColor;
void main() {
    vec4 prev = subpassLoad(uPrev);
    outColor = vec4(prev.r + (1.0 / 255.0), prev.g + (2.0 / 255.0), 0.5, 1.0);
}
