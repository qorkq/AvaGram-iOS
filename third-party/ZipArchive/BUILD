 
load("@rules_cc//cc:objc_library.bzl", "objc_library")

objc_library(
    name = "ZipArchive",
    enable_modules = True,
    module_name = "ZipArchive",
    srcs = glob([
        "Sources/*.m",
        "Sources/minizip/*.h",
        "Sources/minizip/*.c",
    ]),
    hdrs = glob([
        "PublicHeaders/**/*.h",
    ]),
    includes = [
      "PublicHeaders",
    ],
    copts = [
        "-DHAVE_ZLIB",
        "-DHAVE_INTTYPES_H",
        "-DHAVE_PKCRYPT",
        "-DHAVE_STDINT_H",
        "-DHAVE_WZAES",
    ],
    # minizip's POSIX filename conversion and deflate are needed by
    # standalone test bundles as well as by the application.
    sdk_dylibs = [
        "iconv",
        "z",
    ],
    sdk_frameworks = [
      "Foundation",
    ],
    visibility = [
        "//visibility:public",
    ],
)
