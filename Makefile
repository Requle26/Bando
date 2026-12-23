.PHONY: app dmg universal-dmg release-dmg run test

export DEVELOPER_ID NOTARY_PROFILE

app:
	swift build -c release
	mkdir -p .build/Bando.app/Contents/MacOS
	cp Packaging/Info.plist .build/Bando.app/Contents/Info.plist
	cp "$$(swift build -c release --show-bin-path)/Bando" .build/Bando.app/Contents/MacOS/Bando
	xattr -cr .build/Bando.app
	codesign --force --sign - .build/Bando.app

dmg: app
	rm -rf .build/dmg-staging
	mkdir -p .build/dmg-staging
	cp -R .build/Bando.app .build/dmg-staging/Bando.app
	xattr -cr .build/dmg-staging/Bando.app
	codesign --verify --deep --strict .build/dmg-staging/Bando.app
	ln -s /Applications .build/dmg-staging/Applications
	rm -f .build/Bando.dmg
	hdiutil create -volname Bando -srcfolder .build/dmg-staging -ov -format UDZO .build/Bando.dmg

universal-dmg:
	bash Packaging/release-dmg.sh local

release-dmg:
	bash Packaging/release-dmg.sh notarized

run: app
	open .build/Bando.app

test:
	mkdir -p .build
	swiftc Sources/Bando/AudioSpectrumAnalyzer.swift Tests/AudioSpectrumTests.swift -o .build/audio-tests
	.build/audio-tests
	swiftc Sources/Bando/MenuBarSpace.swift Tests/MenuBarSpaceTests.swift -o .build/menu-tests
	.build/menu-tests
