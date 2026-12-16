cmake_minimum_required(VERSION 3.22)
project(ObeliskHost LANGUAGES C OBJC)

if(NOT APPLE)
    message(FATAL_ERROR "ObeliskHost requires macOS")
endif()

set(CMAKE_C_STANDARD 11)
set(CMAKE_C_STANDARD_REQUIRED ON)
set(CMAKE_OSX_DEPLOYMENT_TARGET "26.4" CACHE STRING "Minimum macOS deployment target")

add_library(obelisk_host STATIC
    Sources/CObeliskHost/ObeliskHostCore.m
    Sources/CObeliskHost/ObeliskScreenCache.m
    Sources/CObeliskHost/ObeliskAudioQueues.m
)

target_include_directories(obelisk_host
    PUBLIC
        "${CMAKE_CURRENT_SOURCE_DIR}/Sources/CObeliskHost/include"
)

target_compile_options(obelisk_host
    PRIVATE
        -fobjc-arc
        -Wall
        -Wextra
        -Werror
)

target_link_libraries(obelisk_host
    PUBLIC
        "-framework Metal"
        "-framework MetalFX"
        "-framework QuartzCore"
        "-framework AppKit"
        "-framework IOSurface"
        "-framework CoreGraphics"
        "-framework CoreAudio"
        "-framework Foundation"
)

enable_testing()

add_executable(obelisk_host_objc_tests
    Tests/ObeliskHostObjCTests/test_obelisk_host.m
)
target_compile_options(obelisk_host_objc_tests
    PRIVATE
        -fobjc-arc
        -Wall
        -Wextra
        -Werror
)
target_link_libraries(obelisk_host_objc_tests
    PRIVATE
        obelisk_host
)

add_test(NAME obelisk_host_objc_tests COMMAND obelisk_host_objc_tests)
