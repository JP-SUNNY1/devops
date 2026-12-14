// Package version holds build metadata that is injected at link time.
//
// The Dockerfile passes these with:
//
//	-ldflags "-X .../internal/version.Version=1.2.3 -X .../internal/version.Commit=abc1234"
//
// so the running binary can always report exactly which build it is.
package version

var (
	// Version is the semantic version of the build (contents of the VERSION file).
	Version = "dev"
	// Commit is the git commit SHA the build was produced from.
	Commit = "unknown"
)
