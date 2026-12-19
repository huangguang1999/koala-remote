# 目录守卫：Makefile 里的命令都用相对路径，换了目录就不该执行。
# make -C <本仓库路径> 仍然可用（CURDIR 会被设为仓库根目录）。
# 依据 Package.swift 和 relay/go.mod 是否同时存在判断。
ifeq ($(wildcard Package.swift),)
  $(error 请在仓库根目录运行 make（或用 make -C <仓库路径>）；当前目录：$(CURDIR))
else ifeq ($(wildcard relay/go.mod),)
  $(error 请在仓库根目录运行 make（或用 make -C <仓库路径>）；当前目录：$(CURDIR))
endif

# 用 PATH 查找工具，不写死 Homebrew 路径。
SWIFT     ?= swift
XCODEBUILD ?= xcodebuild
XCODEGEN  ?= xcodegen
GO        ?= go

# iOS 模拟器名称（不是 UDID），可通过 `make test-ios IOS_SIMULATOR="iPhone 17"` 覆盖。
IOS_SIMULATOR ?= iPhone 17
IOS_DESTINATION := platform=iOS Simulator,name=$(IOS_SIMULATOR)

# 构建产物放在被 .gitignore 忽略的目录，或放到仓库外。
BUILD_DIR   := build
DERIVED_DIR := $(BUILD_DIR)/ios-derived
# build.sh 会先 cd 到 relay/，所以这里传绝对路径。
RELAY_OUT   := $(CURDIR)/relay/dist

# 检查工具是否在 PATH 中；缺失时打印清楚提示并以非零状态退出。
define require_tool
	@command -v $(1) >/dev/null 2>&1 || { \
		echo "错误：找不到工具 '$(1)'（目标 $(2)）。" >&2; \
		echo "提示：$(3)" >&2; \
		exit 1; \
	}
endef

.DEFAULT_GOAL := help
.PHONY: help generate build-mac test-mac build-ios test-ios test-relay build-relay check clean

help:
	@echo "Koala 开发目标（在仓库根目录运行 make）："
	@echo ""
	@echo "  make help            显示本帮助（默认目标）"
	@echo "  make generate        用 xcodegen generate 生成 Koala.xcodeproj"
	@echo "  make build-mac       swift build（Mac 端 SwiftPM 包）"
	@echo "  make test-mac        swift test（Mac 端 SwiftPM 测试）"
	@echo "  make build-ios       生成工程后构建 iOS App（无签名、通用设备）"
	@echo "  make test-ios        生成工程后在模拟器运行 iOS 测试；"
	@echo "                       模拟器名称用 IOS_SIMULATOR 传入，默认 $(IOS_SIMULATOR)"
	@echo "  make test-relay      relay 的 go vet 和 go test -race"
	@echo "  make build-relay     调用 relay/build.sh 交叉编译中继二进制到 relay/dist/"
	@echo "  make check           依次执行 build-mac、test-mac、build-ios、test-relay"
	@echo "  make clean           删除 $(BUILD_DIR)/ 和 relay/dist/ 下的构建产物"
	@echo ""
	@echo "可覆盖变量：IOS_SIMULATOR=$(IOS_SIMULATOR)、VERSION=<中继版本号>"

generate:
	$(call require_tool,$(XCODEGEN),generate,请安装 XcodeGen（brew install xcodegen），或安装后确认它在 PATH 中)
	$(XCODEGEN) generate

build-mac:
	$(call require_tool,$(SWIFT),build-mac,请安装 Xcode 或 Command Line Tools 并确认 swift 在 PATH 中)
	$(SWIFT) build

test-mac:
	$(call require_tool,$(SWIFT),test-mac,请安装 Xcode 或 Command Line Tools 并确认 swift 在 PATH 中)
	$(SWIFT) test

build-ios: generate
	$(call require_tool,$(XCODEBUILD),build-ios,请安装 Xcode 并确认 xcodebuild 在 PATH 中)
	$(XCODEBUILD) build \
		-project Koala.xcodeproj \
		-scheme KoalaiOS \
		-destination 'generic/platform=iOS' \
		-derivedDataPath $(DERIVED_DIR) \
		CODE_SIGNING_ALLOWED=NO

# 只写不跑（模拟器分给其它任务）；名字用通用机型，不写 UDID。
test-ios: generate
	$(call require_tool,$(XCODEBUILD),test-ios,请安装 Xcode 并确认 xcodebuild 在 PATH 中)
	$(XCODEBUILD) test \
		-project Koala.xcodeproj \
		-scheme KoalaiOS \
		-destination '$(IOS_DESTINATION)' \
		-derivedDataPath $(DERIVED_DIR) \
		CODE_SIGNING_ALLOWED=NO

test-relay:
	$(call require_tool,$(GO),test-relay,请安装 Go（版本见 relay/go.mod）并确认 go 在 PATH 中)
	cd relay && $(GO) vet ./... && $(GO) test -race ./...

build-relay:
	$(call require_tool,$(GO),build-relay,请安装 Go（版本见 relay/go.mod）并确认 go 在 PATH 中)
	OUT_DIR='$(RELAY_OUT)' GO_BIN='$(GO)' VERSION='$(VERSION)' ./relay/build.sh

check: build-mac test-mac build-ios test-relay

clean:
	rm -rf $(BUILD_DIR) $(RELAY_OUT)
