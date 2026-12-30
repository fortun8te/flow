# Flow development helpers

.PHONY: build install clean

build:
	@./scripts/build-install.sh

install:
	@./scripts/build-install.sh --install

clean:
	@rm -rf .build
