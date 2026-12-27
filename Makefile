.PHONY: app dmg universal-dmg release-dmg run test

export DEVELOPER_ID NOTARY_PROFILE

app:
	bash Packaging/release-dmg.sh app

dmg: universal-dmg
	cp .build/Bando-universal.dmg .build/Bando.dmg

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

.PHONY: test-panels
test-panels:
	mkdir -p .build
	swiftc $(filter-out Sources/Bando/main.swift,$(wildcard Sources/Bando/*.swift)) Tests/PanelTests.swift -o .build/panel-tests
	.build/panel-tests
