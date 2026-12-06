package main

import (
	"encoding/json"
	"fmt"
	"os"
	"strconv"
	"syscall"
	"unsafe"
)

func main() {
	if len(os.Args) != 2 {
		fmt.Fprintln(os.Stderr, "usage: sched-getaffinity-to-json BYTES")
		os.Exit(1)
	}
	size, err := strconv.Atoi(os.Args[1])
	if err != nil || size < 1 || size > 8192 {
		fmt.Fprintln(os.Stderr, "BYTES must be between 1 and 8192")
		os.Exit(1)
	}

	mask := make([]byte, size)
	rc, _, errno := syscall.Syscall(
		syscall.SYS_SCHED_GETAFFINITY,
		0,
		uintptr(size),
		uintptr(unsafe.Pointer(&mask[0])),
	)
	result := int64(rc)
	cpus := make([]int, 0)
	if errno != 0 {
		result = -1
	} else {
		for i, value := range mask {
			for bit := 0; bit < 8; bit++ {
				if value&(1<<bit) != 0 {
					cpus = append(cpus, i*8+bit)
				}
			}
		}
	}

	if err := json.NewEncoder(os.Stdout).Encode(struct {
		WordBits       int   `json:"word_bits"`
		RequestedBytes int   `json:"requested_bytes"`
		ReturnValue    int64 `json:"return_value"`
		Errno          int   `json:"errno"`
		CPUs           []int `json:"cpus"`
	}{
		WordBits:       strconv.IntSize,
		RequestedBytes: size,
		ReturnValue:    result,
		Errno:          int(errno),
		CPUs:           cpus,
	}); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
