# Development environment and tasks for galdr, realised by roc-blueprint.
#
#     blueprint run fetch-link-inputs  # the locked linker inputs, once per checkout
#     blueprint run build-host         # host for this machine, staged into platform/targets
#     blueprint run build-release      # host for every target
#     blueprint run test-host          # Zig host unit tests
#     blueprint shell                  # the development environment
#
# The Zig release matches roc-platform-template-zig. Bare `roc` is the nightly
# pinned in .roc-version, which the machine provides.
app [config] { pf: platform "https://github.com/lukewilliamboswell/roc-blueprint/releases/download/0.13.0/DBtzmMfrSgt6nCGVAcZYCVPxWbhpqw3MXpm6sdQzMn4v.tar.zst" }

config = [
	Name("galdr"),
	Systems(["x86_64-linux", "aarch64-linux", "aarch64-darwin", "x86_64-darwin", "x86_64-windows"]),
	Environment(
		"dev",
		[
			# host/build.zig.zon names the same version.
			Programs(
				[
					Fetch(
						"zig",
						|system| match system {
							"x86_64-linux" => Archive("https://ziglang.org/download/0.17.0/zig-x86_64-linux-0.17.0.tar.xz", TarXz, "zig-x86_64-linux-0.17.0/zig")
							"aarch64-linux" => Archive("https://ziglang.org/download/0.17.0/zig-aarch64-linux-0.17.0.tar.xz", TarXz, "zig-aarch64-linux-0.17.0/zig")
							"aarch64-darwin" => Archive("https://ziglang.org/download/0.17.0/zig-aarch64-macos-0.17.0.tar.xz", TarXz, "zig-aarch64-macos-0.17.0/zig")
							"x86_64-darwin" => Archive("https://ziglang.org/download/0.17.0/zig-x86_64-macos-0.17.0.tar.xz", TarXz, "zig-x86_64-macos-0.17.0/zig")
							"x86_64-windows" => Archive("https://ziglang.org/download/0.17.0/zig-x86_64-windows-0.17.0.zip", Zip, "zig-x86_64-windows-0.17.0/zig.exe")
							_ => Unavailable
						},
					),
				],
			),
			Expect(["roc"]),
		],
	),
	Shell("default", [Use("dev")]),
	Task("fetch-link-inputs", [Use("dev"), Run(["zig", "build", "--build-file", "host/build.zig", "fetch-link-inputs"])]),
	Task("build-host", [Use("dev"), Run(["zig", "build", "--build-file", "host/build.zig", "native", "-Doptimize=ReleaseSafe"])]),
	Task("build-release", [Use("dev"), Run(["zig", "build", "--build-file", "host/build.zig", "-Doptimize=ReleaseSafe"])]),
	Task("test-host", [Use("dev"), Run(["zig", "build", "--build-file", "host/build.zig", "test"])]),
]
