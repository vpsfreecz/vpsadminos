package main

import (
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"runtime"
	"strconv"
	"syscall"
	"unsafe"
)

func main() {
	if len(os.Args) < 2 || len(os.Args) > 3 {
		fmt.Fprintln(os.Stderr, "usage: sched-getaffinity-to-json BYTES [--sentinel|--fault]")
		os.Exit(1)
	}
	mode := ""
	if len(os.Args) == 3 {
		mode = os.Args[2]
		if mode != "--sentinel" && mode != "--fault" {
			fmt.Fprintln(os.Stderr, "unknown buffer mode")
			os.Exit(1)
		}
	}
	size, err := strconv.Atoi(os.Args[1])
	if err != nil || size < 0 || size > 8192 || (size == 0 && mode == "") {
		fmt.Fprintln(os.Stderr, "BYTES must be between 1 and 8192 (or 0 with a buffer mode)")
		os.Exit(1)
	}

	// Guards make writes outside the requested extent visible. The original
	// one-argument mode retains its zero-initialized buffer and JSON fields.
	const guard = 16
	buffer := make([]byte, size+2*guard)
	if mode == "--sentinel" {
		for i := range buffer {
			buffer[i] = 0xa5
		}
	}
	mask := buffer[guard : guard+size]
	ptr := unsafe.Pointer(&buffer[guard])
	if mode == "--fault" {
		ptr = nil
	}
	rc, _, errno := syscall.Syscall(
		syscall.SYS_SCHED_GETAFFINITY,
		0,
		uintptr(size),
		uintptr(ptr),
	)
	runtime.KeepAlive(buffer)
	result := int64(rc)
	cpus := make([]int, 0)
	if errno != 0 {
		result = -1
	} else {
		for i, value := range mask[:int(rc)] {
			for bit := 0; bit < 8; bit++ {
				if value&(1<<bit) != 0 {
					cpus = append(cpus, i*8+bit)
				}
			}
		}
	}

	syscallNumber := 0
	if mode != "" {
		syscallNumber = syscall.SYS_SCHED_GETAFFINITY
	}
	bufferHex := ""
	if mode == "--sentinel" {
		bufferHex = hex.EncodeToString(buffer)
	}
	if err := json.NewEncoder(os.Stdout).Encode(struct {
		WordBits       int    `json:"word_bits"`
		RequestedBytes int    `json:"requested_bytes"`
		ReturnValue    int64  `json:"return_value"`
		Errno          int    `json:"errno"`
		CPUs           []int  `json:"cpus"`
		SyscallNumber  int    `json:"syscall_number,omitempty"`
		BufferHex      string `json:"buffer_hex,omitempty"`
	}{
		WordBits:       strconv.IntSize,
		RequestedBytes: size,
		ReturnValue:    result,
		Errno:          int(errno),
		CPUs:           cpus,
		SyscallNumber:  syscallNumber,
		BufferHex:      bufferHex,
	}); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
