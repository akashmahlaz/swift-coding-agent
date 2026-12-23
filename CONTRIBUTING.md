# Contributing to Silicon

Thanks for helping improve Silicon. Bug reports, focused fixes, tests, documentation, accessibility improvements, and provider integrations are all welcome.

## Before you start

- Read the [README](README.md) for requirements and the project overview.
- For substantial changes, open an issue first so we can agree on the scope and approach.
- Check existing issues and pull requests to avoid duplicated work.
- Never commit API keys, credentials, personal data, or real conversation contents. Use test fixtures with synthetic data.

## Development setup

Silicon currently targets Apple Silicon and macOS 27.3 or later and requires Xcode 27.3 or later. Clone the repository and open its Xcode project:

```sh
git clone https://github.com/akashmahlaz/swift-coding-agent.git
cd swift-coding-agent
open agent.xcodeproj
```

Select the `agent` scheme to build and run. Build from Terminal with:

```sh
xcodebuild build -project agent.xcodeproj -target agent CODE_SIGNING_ALLOWED=NO
```

An `agentTests` target exists, but its test action is not yet configured for `xcodebuild test`. Until that is fixed, report the build command and any relevant manual checks in your pull request.

Some app features require provider credentials or specific Apple platform capabilities. Do not add credentials to the repository or tests.

## Where to make changes

- `agent/Runtime/`: agent behavior, tools, and model adapters.
- `agent/Services/`: workspace, provider, and macOS integrations.
- `agent/Models/`: domain and persistence models.
- `agent/Views/`: SwiftUI interface.
- `agentTests/`: tests.

Prefer a focused change consistent with nearby patterns. Add or update tests when changing behavior, and update docs when user-facing behavior or setup changes.

## Pull requests

1. Keep the pull request focused and describe the user-visible problem and solution.
2. Include screenshots or a short recording for visible UI changes where practical.
3. Run the tests above and report the exact command and result. If you cannot run them, explain why.
4. Note platform limitations, provider requirements, and any follow-up work.
5. Be responsive to review feedback; maintainers may request changes before merging.

By submitting a contribution, you agree that it may be distributed under the repository's MIT License.