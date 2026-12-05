# Colour Store shared retouch core (port of reference/retouch_lab_v1).
# Depends only on OpenCV core + imgproc (Apache-2.0). Builds for Android, macOS, iOS, Windows, Linux.
cmake_minimum_required(VERSION 3.18)
project(cs_retouch CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)

if(NOT TARGET opencv_core OR NOT TARGET opencv_imgproc)
  find_package(OpenCV REQUIRED COMPONENTS core imgproc)
endif()

add_library(cs_retouch STATIC
  src/filters.cpp
  src/masks.cpp
  src/layers.cpp
  src/pipeline.cpp)
target_include_directories(cs_retouch PUBLIC include PRIVATE src)
target_link_libraries(cs_retouch PUBLIC opencv_core opencv_imgproc)
target_compile_options(cs_retouch PRIVATE $<$<CXX_COMPILER_ID:GNU,Clang,AppleClang>:-Wall -Wno-sign-compare>)

option(CS_RETOUCH_PYTHON "Build the Python binding (Mac app, parity tests)" OFF)
if(CS_RETOUCH_PYTHON)
  find_package(pybind11 CONFIG REQUIRED)
  pybind11_add_module(cs_retouch_py python/bindings.cpp)
  set_target_properties(cs_retouch_py PROPERTIES OUTPUT_NAME cs_retouch)
  target_link_libraries(cs_retouch_py PRIVATE cs_retouch)
endif()
