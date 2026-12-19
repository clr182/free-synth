CXX ?= clang++
CXXFLAGS ?= -std=c++17 -O2 -Wall -Wextra
FRAMEWORKS = -framework AudioToolbox -framework CoreAudio -framework CoreFoundation

fmrec: main.cpp
	$(CXX) $(CXXFLAGS) $< -o $@ $(FRAMEWORKS)

clean:
	rm -f fmrec

.PHONY: clean
