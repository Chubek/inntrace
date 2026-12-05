cmake_minimum_required(VERSION 3.20)

project(InnTRACE VERSION 0.1.0 LANGUAGES C)

include(GNUInstallDirs)

if(MSVC)
  set(INNTRACE_TEX82_DEFAULT OFF)
else()
  set(INNTRACE_TEX82_DEFAULT ON)
endif()
option(INNTRACE_BUILD_TEX82 "Build the bundled TeX82 report engine" ${INNTRACE_TEX82_DEFAULT})
option(INNTRACE_BUILD_FUZZERS "Build the libFuzzer harnesses (Clang and libruby headers required)" OFF)
option(INNTRACE_INSTALL_APPLICATION "Install the Ruby/Python application tree" ON)
option(INNTRACE_INSTALL_BROWSER "Install third_party/browser (Lightpanda source and built binary if present)" ON)
option(INNTRACE_INSTALL_GUI "Install the native Glimmer/LibUI GUI sources (LibUI gems are installed by install.sh/Install.ps1)" OFF)

set(INNTRACE_DATADIR "${CMAKE_INSTALL_DATADIR}/inntrace" CACHE PATH
    "Directory for the InnTRACE application, relative to the install prefix or absolute")

if(IS_ABSOLUTE "${INNTRACE_DATADIR}")
  set(INNTRACE_FULL_DATADIR "${INNTRACE_DATADIR}")
else()
  set(INNTRACE_FULL_DATADIR "${CMAKE_INSTALL_PREFIX}/${INNTRACE_DATADIR}")
endif()

if(NOT CMAKE_BUILD_TYPE AND NOT CMAKE_CONFIGURATION_TYPES)
  set(CMAKE_BUILD_TYPE Release CACHE STRING "Build type" FORCE)
endif()

if(INNTRACE_BUILD_TEX82)
  add_executable(tex82 bin/TeX82.c)
  set_target_properties(tex82 PROPERTIES C_STANDARD 11 C_STANDARD_REQUIRED ON)
  if(UNIX)
    target_link_libraries(tex82 PRIVATE m)
  endif()
  if(INNTRACE_INSTALL_APPLICATION)
    install(TARGETS tex82 RUNTIME DESTINATION "${INNTRACE_DATADIR}/bin")
  else()
    install(TARGETS tex82 RUNTIME DESTINATION "${CMAKE_INSTALL_BINDIR}")
  endif()
endif()

if(INNTRACE_BUILD_FUZZERS)
  if(NOT CMAKE_C_COMPILER_ID MATCHES "Clang")
    message(FATAL_ERROR
      "INNTRACE_BUILD_FUZZERS requires Clang with libFuzzer. "
      "Configure with -DCMAKE_C_COMPILER=clang or use fuzz/build.sh.")
  endif()
  find_package(Ruby 3.1 REQUIRED)

  set(INNTRACE_FUZZ_TARGETS
      config provider envelope competitors ipc)
  foreach(target IN LISTS INNTRACE_FUZZ_TARGETS)
    add_executable("${target}-fuzzer" fuzz/driver.c)
    target_include_directories("${target}-fuzzer" PRIVATE ${Ruby_INCLUDE_DIRS})
    target_link_libraries("${target}-fuzzer" PRIVATE ${Ruby_LIBRARIES})
    target_compile_definitions("${target}-fuzzer" PRIVATE
      "FUZZ_MODE=\"${target}\""
      "FUZZ_TARGETS=\"${CMAKE_CURRENT_SOURCE_DIR}/fuzz/targets.rb\"")
    target_compile_options("${target}-fuzzer" PRIVATE
      -fsanitize=fuzzer -fno-omit-frame-pointer -g)
    target_link_options("${target}-fuzzer" PRIVATE -fsanitize=fuzzer)
    set_target_properties("${target}-fuzzer" PROPERTIES
      RUNTIME_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}/fuzz/bin")
  endforeach()
endif()

if(INNTRACE_INSTALL_APPLICATION)
  if(NOT EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/inntrace.rb")
    message(FATAL_ERROR "inntrace.rb is missing; run CMake from the repository root")
  endif()

  install(FILES
    inntrace.rb
    README.md
    InnTRACE.toml.example
    trace.example.json
    properties.example.json
    competitors.example.json
    DESTINATION "${INNTRACE_DATADIR}")

  install(DIRECTORY lib sql docs test
    DESTINATION "${INNTRACE_DATADIR}"
    USE_SOURCE_PERMISSIONS
    PATTERN "__pycache__" EXCLUDE
    PATTERN "*.pyc" EXCLUDE)

  install(DIRECTORY bin/
    DESTINATION "${INNTRACE_DATADIR}/bin"
    USE_SOURCE_PERMISSIONS
    PATTERN "__pycache__" EXCLUDE
    PATTERN "*.pyc" EXCLUDE
    PATTERN "tex82" EXCLUDE)

  # fuzz/bin and fuzz/corpus are build products.  The fuzz sources and seeds
  # stay installed so docs/fuzzing.md and fuzz/run.sh remain usable.
  install(DIRECTORY fuzz/
    DESTINATION "${INNTRACE_DATADIR}/fuzz"
    USE_SOURCE_PERMISSIONS
    PATTERN "bin" EXCLUDE
    PATTERN "corpus" EXCLUDE
    PATTERN "artifacts" EXCLUDE
    PATTERN "__pycache__" EXCLUDE
    PATTERN "*.pyc" EXCLUDE)

  if(UNIX)
    configure_file(cmake/inntrace.in "${CMAKE_CURRENT_BINARY_DIR}/inntrace" @ONLY)
    install(PROGRAMS "${CMAKE_CURRENT_BINARY_DIR}/inntrace"
      DESTINATION "${CMAKE_INSTALL_BINDIR}")
  endif()
endif()

if(INNTRACE_INSTALL_GUI)
  if(NOT INNTRACE_INSTALL_APPLICATION)
    message(FATAL_ERROR
      "INNTRACE_INSTALL_GUI requires INNTRACE_INSTALL_APPLICATION. "
      "The GUI launcher lives in the application tree.")
  endif()

  set(INNTRACE_LIBUI_VERSION_FILE
      "${CMAKE_CURRENT_SOURCE_DIR}/third_party/LibUI/lib/libui/version.rb")
  if(NOT EXISTS "${INNTRACE_LIBUI_VERSION_FILE}")
    message(FATAL_ERROR
      "third_party/LibUI is not initialized. Run "
      "'git submodule update --init third_party/LibUI' (tag v0.1.2), or "
      "configure with -DINNTRACE_INSTALL_GUI=OFF.")
  endif()
  file(READ "${INNTRACE_LIBUI_VERSION_FILE}" INNTRACE_LIBUI_VERSION_SOURCE)
  if(NOT INNTRACE_LIBUI_VERSION_SOURCE MATCHES
      "VERSION[ \t]*=[ \t]*['\"]0\\.1\\.2['\"]")
    message(FATAL_ERROR
      "third_party/LibUI must be tag v0.1.2 to match glimmer-dsl-libui. "
      "Run: git -C third_party/LibUI checkout v0.1.2")
  endif()

  if(EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/lib/gui.rb")
    install(FILES lib/gui.rb DESTINATION "${INNTRACE_DATADIR}/lib")
  else()
    message(WARNING
      "lib/gui.rb is not present yet; the GUI launcher will be missing from this install.")
  endif()
  if(IS_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}/lib/gui")
    install(DIRECTORY lib/gui/
      DESTINATION "${INNTRACE_DATADIR}/lib/gui"
      USE_SOURCE_PERMISSIONS
      PATTERN "__pycache__" EXCLUDE
      PATTERN "*.pyc" EXCLUDE)
  endif()
  install(FILES docs/gui-install.md DESTINATION "${INNTRACE_DATADIR}/docs" OPTIONAL)
  message(STATUS
    "GUI sources enabled. Install LibUI v0.1.2 and glimmer-dsl-libui with "
    "'./install.sh --gui' or './Install.ps1 -Gui'; direct CMake installs only "
    "copy the Ruby GUI sources.")
endif()

if(INNTRACE_INSTALL_BROWSER)
  set(INNTRACE_BROWSER_SOURCE "${CMAKE_CURRENT_SOURCE_DIR}/third_party/browser")
  if(NOT EXISTS "${INNTRACE_BROWSER_SOURCE}/README.md")
    message(FATAL_ERROR
      "third_party/browser is not initialized. Run "
      "'git submodule update --init third_party/browser', or configure with "
      "-DINNTRACE_INSTALL_BROWSER=OFF to omit the competitor browser.")
  endif()

  # Install the Lightpanda source tree so the browser can be rebuilt and so
  # bin/inntrace-agent can find zig-out/bin/lightpanda after a build.  Build
  # products and caches are deliberately not installed wholesale.
  install(DIRECTORY "${INNTRACE_BROWSER_SOURCE}/"
    DESTINATION "${INNTRACE_DATADIR}/third_party/browser"
    USE_SOURCE_PERMISSIONS
    PATTERN ".git" EXCLUDE
    PATTERN ".lp-cache" EXCLUDE
    PATTERN "zig-cache" EXCLUDE
    PATTERN ".zig-cache" EXCLUDE
    PATTERN "zig-out" EXCLUDE
    PATTERN "v8" EXCLUDE
    PATTERN "node_modules" EXCLUDE
    PATTERN "snapshot.bin" EXCLUDE
    PATTERN "__pycache__" EXCLUDE)

  if(EXISTS "${INNTRACE_BROWSER_SOURCE}/zig-out")
    # Install the whole output directory so a shared V8 library or other
    # companion files travel with the executable.
    install(DIRECTORY "${INNTRACE_BROWSER_SOURCE}/zig-out/"
      DESTINATION "${INNTRACE_DATADIR}/third_party/browser/zig-out"
      USE_SOURCE_PERMISSIONS)
  else()
    message(STATUS
      "third_party/browser has no zig-out; the source tree is installed "
      "and the browser can be built in place later.")
  endif()
endif()

if(INNTRACE_INSTALL_BROWSER AND NOT INNTRACE_INSTALL_APPLICATION)
  message(STATUS
    "INNTRACE_INSTALL_APPLICATION=OFF installs the browser tree without the "
    "InnTRACE application that launches it.")
endif()
