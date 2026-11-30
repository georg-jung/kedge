# Convenience targets. See README.md.
.PHONY: engine engine-test xcode kit-test app app-test ui-test coverage clean

engine:
	scripts/build-engine.sh

engine-test:
	dotnet run --project engine/tests/Kedge.Engine.Tests -c Release

kit-test: engine
	cd apple/KedgeKit && swift test

xcode: engine
	cd apple && xcodegen generate

app: xcode
	xcodebuild -project apple/Kedge.xcodeproj -scheme Kedge -configuration Debug \
	  -derivedDataPath apple/build CODE_SIGN_IDENTITY=- build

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
