CXX ?= clang++
CXXFLAGS ?= -std=c++17 -O2 -Wall -Wextra
FRAMEWORKS = -framework AudioToolbox -framework CoreAudio -framework CoreFoundation

# The command-line recorder. The Mac app is built separately: see ui/Makefile.
fmrec: main.cpp recorder.cpp recorder.h
	$(CXX) $(CXXFLAGS) main.cpp recorder.cpp -o $@ $(FRAMEWORKS)

clean:
	rm -f fmrec

.PHONY: clean
