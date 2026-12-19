# Builds "FM Recorder.app", the Mac app front-end for the fmrec engine.
#
#   make        build the app into build/
#   make run    build and open it
#   make clean  remove build/

APP    := build/FM Recorder.app
ARCH   := $(shell uname -m)
MINOS  := 13.0
FRAMEWORKS := -framework AudioToolbox -framework CoreAudio -framework CoreFoundation

app:
	mkdir -p "$(APP)/Contents/MacOS"
	clang++ -std=c++17 -O2 -Wall -Wextra -mmacosx-version-min=$(MINOS) -c ../recorder.cpp -o build/recorder.o
	swiftc -O -parse-as-library -target $(ARCH)-apple-macos$(MINOS) \
		-import-objc-header ../recorder.h \
		Sources/*.swift build/recorder.o -lc++ $(FRAMEWORKS) \
		-o "$(APP)/Contents/MacOS/FMRecorder"
	cp Info.plist "$(APP)/Contents/Info.plist"
	codesign --force --sign - "$(APP)"

run: app
	open "$(APP)"

clean:
	rm -rf build

.PHONY: app run clean
