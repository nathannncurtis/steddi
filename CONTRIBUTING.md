# Contributing

## Report a bug

Open an issue with:
- What you expected and what happened
- The steps to repeat it
- Your iPhone model, iOS version and Steddi version (Settings > About)

Leave out your home, work and other real locations. For a security problem, follow [SECURITY.md](SECURITY.md) instead.

## Change the code

1. Set up the project with [docs/SETUP.md](docs/SETUP.md).
2. Make one change per pull request, and say what it changes for the driver.
3. Add a test that fails without your fix.
4. Run `xcodegen generate` if you added, moved or deleted a file.

Test coordinates must be invented or public landmarks. A new web address in the app must also be named in [docs/PRIVACY_POLICY.md](docs/PRIVACY_POLICY.md), and a test checks that.
