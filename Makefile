# Convenience targets. See README.md.
.PHONY: engine engine-test xcode kit-test app clean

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

clean:
	rm -rf build apple/build apple/Kedge.xcodeproj
