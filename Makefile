.PHONY: app run test

app:
	swift build -c release
	mkdir -p .build/Bando.app/Contents/MacOS
	cp Packaging/Info.plist .build/Bando.app/Contents/Info.plist
	cp "$$(swift build -c release --show-bin-path)/Bando" .build/Bando.app/Contents/MacOS/Bando
	xattr -cr .build/Bando.app
	codesign --force --sign - .build/Bando.app

run: app
	open .build/Bando.app

test:
	mkdir -p .build
	swiftc Sources/Bando/AudioSpectrumAnalyzer.swift Tests/AudioSpectrumTests.swift -o .build/audio-tests
	.build/audio-tests
	swiftc Sources/Bando/MenuBarSpace.swift Tests/MenuBarSpaceTests.swift -o .build/menu-tests
	.build/menu-tests
