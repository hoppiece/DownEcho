.PHONY: build install test

build:
	./build.sh distribution

install:
	./Scripts/install.sh

test:
	./build.sh unit
