# Convenience targets. See README.md.
.PHONY: engine engine-test xcode kit-test app app-test ui-test screenshots coverage clean

engine:
	scripts/build-engine.sh

engine-test:
	dotnet run --project engine/tests/Kedge.Engine.Tests -c Release

kit-test: engine
	cd apple/KedgeKit && swift test

xcode: engine
	cd apple && xcodegen generate

# The app, ad-hoc signed without entitlements and the hardened runtime, as
# `make ui-test` and CI build it, so it needs no development team. It runs, but
# without the sandbox and the app group, and AutoFill doesn't work: the app and
# the AutoFill extension both have the credential provider entitlement, which
# needs a team. For a real build, set DEVELOPMENT_TEAM in
# apple/Config/Local.xcconfig and build from Xcode (see README.md).
app: xcode
	xcodebuild -project apple/Kedge.xcodeproj -scheme Kedge -configuration Debug \
	  -derivedDataPath apple/build CODE_SIGN_IDENTITY=- CODE_SIGN_ENTITLEMENTS= ENABLE_HARDENED_RUNTIME=NO build

# The app's unit tests, built as CI builds them.
app-test: xcode
	xcodebuild -project apple/Kedge.xcodeproj -scheme Kedge -configuration Debug \
	  -derivedDataPath apple/build CODE_SIGNING_ALLOWED=NO test

# End-to-end UI tests, built as CI builds them (ad-hoc, without the sandbox
# and the hardened runtime).
# They take over the mouse and keyboard for a few minutes.
ui-test: xcode
	xcodebuild -project apple/Kedge.xcodeproj -scheme KedgeUITests -configuration Debug \
	  -derivedDataPath apple/build-ui CODE_SIGN_IDENTITY=- CODE_SIGN_ENTITLEMENTS= ENABLE_HARDENED_RUNTIME=NO test

# Screenshots of the main screens, light and dark, into build/screenshots
# (ScreenshotTests; CI: .github/workflows/screenshots.yml). Like ui-test, it
# takes over the mouse and keyboard. Exports what was taken also when a
# screen fails.
screenshots: xcode
	rm -rf build/screenshots build/screenshots.xcresult
	TEST_RUNNER_KEDGE_SCREENSHOTS=1 xcodebuild -project apple/Kedge.xcodeproj -scheme KedgeUITests \
	  -configuration Debug -derivedDataPath apple/build-ui -resultBundlePath build/screenshots.xcresult \
	  -only-testing:KedgeUITests/ScreenshotTests \
	  CODE_SIGN_IDENTITY=- CODE_SIGN_ENTITLEMENTS= ENABLE_HARDENED_RUNTIME=NO test; \
	status=$$?; python3 -I scripts/export-screenshots.py build/screenshots.xcresult build/screenshots || status=1; exit $$status

# Line coverage of the engine and KedgeKit (informational, not a gate).
coverage: engine
	mkdir -p build/coverage
	dotnet run --project engine/tests/Kedge.Engine.Tests -c Release -- --coverage \
	  --coverage-output-format cobertura --coverage-output "$(CURDIR)/build/coverage/engine.cobertura.xml" \
	  --coverage-settings "$(CURDIR)/engine/tests/coverage.settings.xml"
	cd apple/KedgeKit && swift test --enable-code-coverage
	python3 -I scripts/coverage-summary.py --cobertura build/coverage/engine.cobertura.xml \
	  --llvm-cov-json "$$(cd apple/KedgeKit && swift test --show-codecov-path)"

clean:
	rm -rf build apple/build apple/build-ui apple/Kedge.xcodeproj
