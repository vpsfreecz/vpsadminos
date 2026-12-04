package main

import (
	"encoding/json"
	"fmt"
	"io"
	"os"
	"strconv"
	"syscall"
)

func writeSysinfo(w io.Writer, info *syscall.Sysinfo_t) error {
	return json.NewEncoder(w).Encode(struct {
		WordBits  int       `json:"word_bits"`
		LoadsRaw  [3]uint32 `json:"loads_raw"`
		Bufferram uint64    `json:"bufferram"`
		Totalswap uint64    `json:"totalswap"`
		Freeswap  uint64    `json:"freeswap"`
		MemUnit   uint32    `json:"mem_unit"`
	}{
		WordBits:  strconv.IntSize,
		LoadsRaw:  info.Loads,
		Bufferram: uint64(info.Bufferram) * uint64(info.Unit),
		Totalswap: uint64(info.Totalswap) * uint64(info.Unit),
		Freeswap:  uint64(info.Freeswap) * uint64(info.Unit),
		MemUnit:   info.Unit,
	})
}

func main() {
	var info syscall.Sysinfo_t
	if err := syscall.Sysinfo(&info); err != nil {
		fmt.Fprintln(os.Stderr, "sysinfo: "+err.Error())
		os.Exit(1)
	}
	if err := writeSysinfo(os.Stdout, &info); err != nil {
		fmt.Fprintln(os.Stderr, "sysinfo: "+err.Error())
		os.Exit(1)
	}
}
