# Development environment and tasks for galdr, realised by roc-blueprint.
#
#     blueprint run fetch-link-inputs  # the locked linker inputs, once per checkout
#     blueprint run build-host         # host for this machine, staged into platform/targets
#     blueprint run build-release      # host for every target
#     blueprint run test-host          # Zig host unit tests
#     blueprint run bundle             # the platform bundle (.tar.zst), in the repository root
#     blueprint run bundle -- --output-dir DIR
#     blueprint run sbom               # SPDX SBOM for the last bundle
#     blueprint shell                  # the development environment
#
# The Zig release matches roc-platform-template-zig. Bare `roc` is the nightly
# pinned in .roc-version, which the machine provides. `roc-stable` is the
# template's tooling nightly; it runs the release scripts under scripts/.
app [config] { pf: platform "https://github.com/lukewilliamboswell/roc-blueprint/releases/download/0.13.0/DBtzmMfrSgt6nCGVAcZYCVPxWbhpqw3MXpm6sdQzMn4v.tar.zst" }

import pf.Recipes

config = [
	Name("galdr"),
	Systems(["x86_64-linux", "aarch64-linux", "aarch64-darwin", "x86_64-darwin", "x86_64-windows"]),
	Environment(
		"scripts",
		[
			Programs([Fetch("roc-stable", Recipes.roc_nightly("nightly-2026-10-09-258ab27"))]),
			RocPackages([
				"https://github.com/roc-lang/basic-cli/releases/download/0.25.0/CZsY7tYZwR3rj9kYbpaCfxki2yVAaRL8bBwMLvB2xkbA.tar.zst",
			]),
		],
	),
	Environment(
		"dev",
		[
			Extend("scripts"),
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
			Expect(["roc", "sha256sum"]),
		],
	),
	Shell("default", [Use("dev")]),
	Task("fetch-link-inputs", [Use("dev"), Run(["zig", "build", "--build-file", "host/build.zig", "fetch-link-inputs"])]),
	Task("build-host", [Use("dev"), Run(["zig", "build", "--build-file", "host/build.zig", "native", "-Doptimize=ReleaseSafe"])]),
	Task("build-release", [Use("dev"), Run(["zig", "build", "--build-file", "host/build.zig", "-Doptimize=ReleaseSafe"])]),
	Task("test-host", [Use("dev"), Run(["zig", "build", "--build-file", "host/build.zig", "test"])]),
	Task("bundle", [Use("dev"), Run(["roc-stable", "scripts/bundle.roc", "--"])]),
	Task("sbom", [Use("dev"), Run(["roc-stable", "scripts/sbom.roc"])]),
	Task("script-tests", [Use("scripts"), Run(["roc-stable", "test", "scripts/src/Bundle.roc"])]),
]
