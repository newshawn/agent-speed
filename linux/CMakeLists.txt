cmake_minimum_required(VERSION 3.22)
project(AgentSpeedLinux VERSION 1.8.0 LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)
set(CMAKE_EXPORT_COMPILE_COMMANDS ON)

option(AGENTSPEED_BUILD_TESTS "Build the core tests" OFF)
option(AGENTSPEED_BUILD_APP "Build the Qt application" OFF)
option(AGENTSPEED_BUILD_RELAY "Build the relay for remote hosts (REMOTE 3)" ON)
option(AGENTSPEED_STATIC "Link executables fully statically (the musl relay build)" OFF)

if(CMAKE_CXX_COMPILER_ID MATCHES "GNU|Clang")
    add_compile_options(-Wall -Wextra -Wpedantic -Wshadow -Wconversion -Wno-sign-conversion)
endif()

add_subdirectory(core)

# QUOTAS 5.5: the status line helper, installed beside the app's executable.
if((AGENTSPEED_BUILD_APP OR AGENTSPEED_BUILD_TESTS) AND EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/statusline/CMakeLists.txt")
    add_subdirectory(statusline)
endif()

if(AGENTSPEED_BUILD_APP AND EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/app/CMakeLists.txt")
    add_subdirectory(app)
endif()

if(AGENTSPEED_BUILD_RELAY)
    add_subdirectory(relay)
endif()

if(AGENTSPEED_BUILD_TESTS AND EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/tests/CMakeLists.txt")
    enable_testing()
    add_subdirectory(tests)
    if(AGENTSPEED_BUILD_RELAY AND EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/relay/tests/CMakeLists.txt")
        add_subdirectory(relay/tests)
    endif()
endif()
