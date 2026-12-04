#!/usr/bin/env bash
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
ln -s "$repo/initcpp.sh" "$work/initcpp"
cd "$work"
export GIT_AUTHOR_NAME="Catalog CI" GIT_COMMITTER_NAME="Catalog CI"
export GIT_AUTHOR_EMAIL="ci@example.invalid" GIT_COMMITTER_EMAIL="ci@example.invalid"
export GIT_LFS_SKIP_SMUDGE=1
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=commit.gpgsign GIT_CONFIG_VALUE_0=false
export CMAKE_TOOLCHAIN_FILE="$work/ci-toolchain.cmake"
printf '%s\n' 'set(GLFW_BUILD_WAYLAND OFF CACHE BOOL "")' > "$CMAKE_TOOLCHAIN_FILE"

mode=()
[[ "${1:-}" == fetch-content ]] && mode=(--fetch-content)

configure() {
    cmake -S "$1" -B "$1/build" -G Ninja -DCMAKE_BUILD_TYPE=Release \
        -DENABLE_SANITIZERS=OFF -DGLFW_BUILD_WAYLAND=OFF "${@:2}"
}

run_project() {
    local module="$1" name="Probe_$1"
    shift
    ./initcpp "${mode[@]}" -x 23 "$@" "$name"
    if [[ "${#mode[@]}" -eq 0 ]]; then
        while read -r sha path; do
            [[ "$sha" != -* && "$sha" != +* && "$sha" != U* ]]
            [[ "$(git -C "$name/$path" rev-parse HEAD)" == "$sha" ]]
        done < <(git -C "$name" submodule status | awk '{print $1, $2}')
    fi
    if [[ "$module" != Combined ]]; then
        local headers code
        case "$module" in
            glfw) headers='GLFW/glfw3.h'; code='return glfwGetVersionString() == nullptr;' ;;
            glm) headers='glm/glm.hpp'; code='return glm::vec2(0.0F).x != 0.0F;' ;;
            glad) headers='glad/gl.h'; code='return glad_glGetString != nullptr;' ;;
            stb) headers='stb_image.h'; code='stbi_image_free(nullptr);' ;;
            imgui) headers='imgui.h backends/imgui_impl_glfw.h backends/imgui_impl_opengl3.h'; code='ImGui::DestroyContext(ImGui::CreateContext()); if (argc > 1) { ImGui_ImplGlfw_Shutdown(); ImGui_ImplOpenGL3_Shutdown(); }' ;;
            fastnoiselite) headers='FastNoiseLite.h'; code='return FastNoiseLite().GetNoise(0.0F, 0.0F) != 0.0F;' ;;
            json) headers='nlohmann/json.hpp'; code='return !nlohmann::json::parse("null").is_null();' ;;
            googletest) headers=''; code='' ;;
            sol2) headers='sol/sol.hpp'; code='sol::state lua;' ;;
            meshoptimizer) headers='meshoptimizer.h'; code='return meshopt_encodeIndexBufferBound(3, 3) == 0;' ;;
            cgltf) headers='cgltf.h'; code='cgltf_options options{}; cgltf_data* data = nullptr; return cgltf_parse(&options, "", 0, &data) == cgltf_result_success;' ;;
            lunasvg) headers='lunasvg.h'; code='return lunasvg::Document::loadFromData("<svg xmlns=\"http://www.w3.org/2000/svg\"/>") == nullptr;' ;;
            tracy) headers='tracy/Tracy.hpp'; code='ZoneScoped;' ;;
            benchmark) headers='benchmark/benchmark.h'; code='benchmark::Initialize(&argc, argv);' ;;
            fastnoise2) headers='FastNoise/FastNoise.h'; code='auto noise = FastNoise::New<FastNoise::Simplex>(); return !noise;' ;;
            ktx) headers='ktx.h'; code='return ktxErrorString(KTX_SUCCESS) == nullptr;' ;;
            joltphysics) headers='Jolt/Jolt.h Jolt/Core/Memory.h'; code='JPH::RegisterDefaultAllocator();' ;;
        esac
        {
            for header in $headers; do printf '#include <%s>\n' "$header"; done
            printf 'int main([[maybe_unused]] int argc, [[maybe_unused]] char** argv) { %s }\n' "$code"
        } > "$name/src/main.cpp"
        if [[ "$module" == sol2 ]]; then
            cat >> "$name/CMakeLists.txt" <<'CMAKE'
find_package(Lua REQUIRED)
target_include_directories(sol2 SYSTEM INTERFACE "${LUA_INCLUDE_DIR}")
target_link_libraries(sol2 INTERFACE ${LUA_LIBRARIES})
CMAKE
        fi
    fi
    configure "$name"
    cmake --build "$name/build" --parallel 2
    "$name/build/$name"
    ctest --test-dir "$name/build" --output-on-failure
}

if ./initcpp --dry-run +imgui -glfw Invalid; then
    echo "Removing a required module should fail." >&2
    exit 1
fi
./initcpp "${mode[@]}" --dry-run +imgui@v1.93.1 Override
while IFS= read -r module; do
    run_project "$module" "+$module"
done < <(sed -n 's/^\[module "\([^"]*\)"\]$/\1/p' "$repo/catalog.ini")
run_project Combined +@gamedev +@graphics +@testing +tracy

if configure Probe_glad -DINITCPP_GLAD_GL_VERSION=9.9 > invalid-glad.log 2>&1; then
    echo "An invalid GLAD API version should fail." >&2
    exit 1
fi
grep -F 'Set INITCPP_GLAD_GL_VERSION' invalid-glad.log
configure Probe_glad -DINITCPP_GLAD_GL_VERSION=4.1
cmake --build Probe_glad/build --parallel 2
