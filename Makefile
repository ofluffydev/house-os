# Nuke built-in rules and variables for faster builds
MAKEFLAGS += -rR
.SUFFIXES:

# Configuration
OUTPUT := house
TOOLCHAIN :=
TOOLCHAIN_PREFIX :=

# Toolchain setup
ifneq ($(TOOLCHAIN),)
	ifeq ($(TOOLCHAIN_PREFIX),)
		TOOLCHAIN_PREFIX := $(TOOLCHAIN)-
	endif
endif

# Set default compiler (override environment if needed)
CC := gcc

# User controllable linker command.
LD := $(TOOLCHAIN_PREFIX)ld

# Defaults overrides for variables if using "llvm" as toolchain.
ifeq ($(TOOLCHAIN),llvm)
	CC := clang
	LD := ld.lld
endif

# Check if CC is Clang for target specification
CC_IS_CLANG := $(shell ! $(CC) --version 2>/dev/null | grep -q '^Target: '; echo $?)
ifeq ($(CC_IS_CLANG),1)
	override CC += -target x86_64-unknown-none-elf
endif

# Compiler and assembler flags
CFLAGS := -g -O2 -pipe -Wall -Wextra -std=gnu11 -ffreestanding \
	-fno-stack-protector -fno-stack-check -fno-lto -fno-PIC \
	-m64 -march=x86-64 -mno-80387 -mno-mmx -mno-sse -mno-sse2 \
	-mno-red-zone -mcmodel=kernel

CPPFLAGS := -I src -DLIMINE_API_REVISION=3 -MMD -MP

NASMFLAGS := -f elf64 -F dwarf -g -Wall

LDFLAGS := -m elf_x86_64 -nostdlib -static -z max-page-size=0x1000 -T linker.lds

# Source file discovery and object file generation
SRCFILES := $(shell find -L src -type f \( -name "*.c" -o -name "*.S" -o -name "*.asm" \) 2>/dev/null | LC_ALL=C sort)
CFILES := $(filter %.c,$(SRCFILES))
ASFILES := $(filter %.S,$(SRCFILES))
NASMFILES := $(filter %.asm,$(SRCFILES))
OBJ := $(addprefix obj/,$(CFILES:.c=.c.o) $(ASFILES:.S=.S.o) $(NASMFILES:.asm=.asm.o))
HEADER_DEPS := $(addprefix obj/,$(CFILES:.c=.c.d) $(ASFILES:.S=.S.d))

# Directories
BIN_DIR := bin
OBJ_DIR := obj
ISO_ROOT := iso_root

# =============================================================================
# Main targets
# =============================================================================

.PHONY: all clean run
.DEFAULT_GOAL := all

all: $(BIN_DIR)/$(OUTPUT)

# Include header dependencies
-include $(HEADER_DEPS)

# =============================================================================
# Build rules
# =============================================================================

# Link the final executable
$(BIN_DIR)/$(OUTPUT): linker.lds $(OBJ) | $(BIN_DIR)
	$(LD) $(OBJ) $(LDFLAGS) -o $@

# Compile C files
$(OBJ_DIR)/%.c.o: %.c | $(OBJ_DIR)
	@mkdir -p $(dir $@)
	$(CC) $(CFLAGS) $(CPPFLAGS) -c $< -o $@

# Compile assembly files
$(OBJ_DIR)/%.S.o: %.S | $(OBJ_DIR)
	@mkdir -p $(dir $@)
	$(CC) $(CFLAGS) $(CPPFLAGS) -c $< -o $@

# Compile NASM files
$(OBJ_DIR)/%.asm.o: %.asm | $(OBJ_DIR)
	@mkdir -p $(dir $@)
	nasm $(NASMFLAGS) $< -o $@

# Create directories
$(BIN_DIR) $(OBJ_DIR):
	mkdir -p $@

# =============================================================================
# Limine bootloader
# =============================================================================

.PHONY: limine-download limine-build limine-clean

limine-download:
	@if [ ! -d limine ]; then \
		echo "Downloading Limine..."; \
		git clone https://github.com/limine-bootloader/limine.git --branch=v9.x-binary --depth=1; \
	fi

limine-build: limine-download
	$(MAKE) -C limine

limine-clean:
	@if [ -d limine ]; then \
		$(MAKE) -C limine clean; \
	fi

# =============================================================================
# ISO image creation
# =============================================================================

.PHONY: iso iso-root iso-clean

iso-root: $(BIN_DIR)/$(OUTPUT) limine-build limine.conf
	@echo "Creating ISO root directory..."
	@rm -rf $(ISO_ROOT)
	@mkdir -p $(ISO_ROOT)/boot/limine $(ISO_ROOT)/EFI/BOOT
	cp -v $(BIN_DIR)/$(OUTPUT) $(ISO_ROOT)/boot/
	cp -v limine.conf limine/limine-bios.sys limine/limine-bios-cd.bin limine/limine-uefi-cd.bin $(ISO_ROOT)/boot/limine/
	@cp -v limine/BOOTX64.EFI $(ISO_ROOT)/EFI/BOOT/ 2>/dev/null || true
	@cp -v limine/BOOTIA32.EFI $(ISO_ROOT)/EFI/BOOT/ 2>/dev/null || true

iso: iso-root
	@echo "Creating bootable ISO..."
	xorriso -as mkisofs -R -r -J -b boot/limine/limine-bios-cd.bin \
		-no-emul-boot -boot-load-size 4 -boot-info-table -hfsplus \
		-apm-block-size 2048 --efi-boot boot/limine/limine-uefi-cd.bin \
		-efi-boot-part --efi-boot-image --protective-msdos-label \
		$(ISO_ROOT) -o $(OUTPUT).iso
	@echo "Installing BIOS boot sector..."
	./limine/limine bios-install $(OUTPUT).iso

iso-clean:
	rm -rf iso_root house.iso

# =============================================================================
# HDD image creation
# =============================================================================

.PHONY: hdd hdd-clean

hdd: $(BIN_DIR)/$(OUTPUT) limine-build limine.conf
	@echo "Creating HDD image..."
	@# Create 64MiB image
	dd if=/dev/zero bs=1M count=0 seek=64 of=image.hdd 2>/dev/null
	@# Create partition table
	PATH=$$PATH:/usr/sbin:/sbin sgdisk image.hdd -n 1:2048 -t 1:ef00 -m 1
	@# Install Limine
	./limine/limine bios-install image.hdd
	@# Format as FAT32
	mformat -i image.hdd@@1M
	@# Create directories
	mmd -i image.hdd@@1M ::/EFI ::/EFI/BOOT ::/boot ::/boot/limine
	@# Copy files
	mcopy -i image.hdd@@1M $(BIN_DIR)/$(OUTPUT) ::/boot
	mcopy -i image.hdd@@1M limine.conf limine/limine-bios.sys ::/boot/limine
	mcopy -i image.hdd@@1M limine/BOOTX64.EFI ::/EFI/BOOT
	mcopy -i image.hdd@@1M limine/BOOTIA32.EFI ::/EFI/BOOT

hdd-clean:
	rm -f image.hdd

# =============================================================================
# Running and testing
# =============================================================================

run: iso
	qemu-system-x86_64 -cdrom $(OUTPUT).iso -m 512M -boot d -serial stdio -no-reboot

run-hdd: hdd
	qemu-system-x86_64 -hda image.hdd -m 512M -serial stdio -no-reboot

# =============================================================================
# Utility targets
# =============================================================================

clean:
	@echo "Cleaning build artifacts..."
	rm -rf build iso_root house.iso

distclean: clean iso-clean hdd-clean limine-clean
	@echo "Cleaning everything..."

help:
	@echo "Available targets:"
	@echo "  all          - Build the kernel (default)"
	@echo "  iso          - Create bootable ISO image"
	@echo "  hdd          - Create bootable HDD image"
	@echo "  run          - Build and run ISO in QEMU"
	@echo "  run-hdd      - Build and run HDD image in QEMU"
	@echo "  clean        - Remove build artifacts"
	@echo "  distclean    - Remove all generated files"
	@echo "  help         - Show this help message"
	@echo ""
	@echo "Limine targets:"
	@echo "  limine-download - Download Limine bootloader"
	@echo "  limine-build    - Build Limine utilities"
	@echo "  limine-clean    - Clean Limine build"

.PHONY: distclean help
