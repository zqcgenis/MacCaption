# 把 whisper.cpp v1.9.6 官方源码（MIT 许可）编成静态库 libwhisper.a。
# 文件清单和编译参数与官方 CMake 一致；macOS 上启用 Metal，其他系统只用 CPU（仅供测试）。
# 兼容 macOS 自带的 GNU Make 3.81；全部使用相对路径，所以工程目录可以带空格。

W := whisper.cpp
G := $(W)/ggml/src
B := ../.build/whisper
OS := $(shell uname -s)
MACHINE := $(shell uname -m)

SRC_BASE := ggml.c ggml.cpp ggml-alloc.c ggml-backend.cpp ggml-backend-meta.cpp ggml-opt.cpp \
            ggml-threading.cpp ggml-quants.c gguf.cpp ggml-backend-dl.cpp ggml-backend-reg.cpp
SRC_CPU  := ggml-cpu.c ggml-cpu.cpp repack.cpp hbm.cpp quants.c traits.cpp binary-ops.cpp \
            unary-ops.cpp vec.cpp ops.cpp amx/amx.cpp amx/mmq.cpp tiled/tiled.cpp tiled/tiled-kernel.cpp
SRC_METAL := ggml-metal.cpp ggml-metal-device.m ggml-metal-device.cpp ggml-metal-common.cpp \
             ggml-metal-context.m ggml-metal-fusion.cpp ggml-metal-ops.cpp ggml-metal-tuning.cpp

ifeq ($(MACHINE),arm64)
SRC_CPU += arch/arm/quants.c arch/arm/repack.cpp
endif
ifeq ($(MACHINE),aarch64)
SRC_CPU += arch/arm/quants.c arch/arm/repack.cpp
endif
ifeq ($(MACHINE),x86_64)
SRC_CPU += arch/x86/quants.c arch/x86/repack.cpp
endif

DEFS := -DNDEBUG -DGGML_SCHED_MAX_COPIES=4 -DGGML_USE_CPU -DGGML_USE_CPU_REPACK \
        -D_XOPEN_SOURCE=600 '-DWHISPER_VERSION="1.9.6"'
INCS := -I$(W)/include -I$(W)/src -I$(W)/ggml/include -I$(G) -I$(G)/ggml-cpu
WARN := -Wno-shorten-64-to-32 -Wno-macro-redefined -Wno-unused-command-line-argument \
        -Wno-deprecated-declarations -Wno-unused-function

OBJS := $(addprefix $(B)/ggml/,$(addsuffix .o,$(SRC_BASE))) \
        $(addprefix $(B)/ggml/ggml-cpu/,$(addsuffix .o,$(SRC_CPU))) \
        $(B)/whisper.cpp.o $(B)/whisper-aneforge.cpp.o

ifeq ($(OS),Darwin)
CC := xcrun clang
CXX := xcrun clang++
ARCHFLAGS := -arch arm64 -mmacosx-version-min=14.0 -mcpu=apple-m1
DEFS += -D_DARWIN_C_SOURCE -DGGML_USE_METAL -DGGML_METAL_EMBED_LIBRARY \
        -DGGML_USE_ACCELERATE -DACCELERATE_NEW_LAPACK -DACCELERATE_LAPACK_ILP64
KERNELS := $(wildcard metal-embed/*.metal)
OBJS += $(addprefix $(B)/ggml/ggml-metal/,$(addsuffix .o,$(SRC_METAL))) \
        $(patsubst metal-embed/%.metal,$(B)/embed/%.o,$(KERNELS))
else
CC := clang
CXX := clang++
ARCHFLAGS := -march=native -fPIC
DEFS += -D_GNU_SOURCE
endif

CFLAGS   := -O3 -std=gnu11 $(ARCHFLAGS) $(DEFS) $(INCS) $(WARN)
CXXFLAGS := -O3 -std=gnu++17 $(ARCHFLAGS) $(DEFS) $(INCS) $(WARN)

all: $(B)/libwhisper.a

$(B)/libwhisper.a: $(OBJS)
	@rm -f $@
	@ar rcs $@ $(OBJS)
	@echo "已生成 libwhisper.a"

$(B)/ggml/%.c.o: $(G)/%.c Makefile
	@mkdir -p $(dir $@)
	@echo "编译 $<"
	@$(CC) $(CFLAGS) -c $< -o $@

$(B)/ggml/%.cpp.o: $(G)/%.cpp Makefile
	@mkdir -p $(dir $@)
	@echo "编译 $<"
	@$(CXX) $(CXXFLAGS) -c $< -o $@

$(B)/ggml/%.m.o: $(G)/%.m Makefile
	@mkdir -p $(dir $@)
	@echo "编译 $<"
	@$(CC) $(CFLAGS) -fno-objc-arc -c $< -o $@

$(B)/whisper.cpp.o: $(W)/src/whisper.cpp $(W)/include/whisper.h Makefile
	@mkdir -p $(dir $@)
	@echo "编译 $<"
	@$(CXX) $(CXXFLAGS) -c $< -o $@

# whisper.cpp 总会引用这个可选后端；不设置 ANEFORGE_ENCODER 环境变量时不会启用。
$(B)/whisper-aneforge.cpp.o: $(W)/src/aneforge/whisper-aneforge.cpp Makefile
	@mkdir -p $(dir $@)
	@echo "编译 $<"
	@$(CXX) $(CXXFLAGS) -c $< -o $@

# Metal 内核源码内嵌进程序，运行时由系统编译，因此不需要安装完整的 Xcode。
$(B)/embed/%.s: metal-embed/%.metal Makefile
	@mkdir -p $(dir $@)
	@printf '.section __DATA,__ggml_metallib\n.globl _ggml_metallib_%s_start\n_ggml_metallib_%s_start:\n.incbin "%s"\n.globl _ggml_metallib_%s_end\n_ggml_metallib_%s_end:\n' $* $* $< $* $* > $@

$(B)/embed/%.o: $(B)/embed/%.s
	@$(CC) $(ARCHFLAGS) -c $< -o $@

.PHONY: all
.SECONDARY:
