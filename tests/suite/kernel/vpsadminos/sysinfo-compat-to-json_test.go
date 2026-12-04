package main

import (
	"bytes"
	"encoding/json"
	"strconv"
	"syscall"
	"testing"
	"unsafe"
)

func TestCompatABI(t *testing.T) {
	var info syscall.Sysinfo_t
	if strconv.IntSize != 32 || unsafe.Sizeof(info) != 64 ||
		unsafe.Offsetof(info.Loads) != 4 || unsafe.Offsetof(info.Bufferram) != 28 ||
		unsafe.Offsetof(info.Totalswap) != 32 || unsafe.Offsetof(info.Freeswap) != 36 ||
		unsafe.Offsetof(info.Unit) != 52 {
		t.Fatal("expected the Linux i386 sysinfo ABI")
	}
}

func TestWriteSysinfo(t *testing.T) {
	for _, c := range []struct {
		name  string
		value uint32
		unit  uint32
	}{
		{"zero", 0, 0},
		{"ordinary", 12345, 4096},
		{"above32bits", 1 << 20, 1 << 20},
		{"above53bits", ^uint32(0), ^uint32(0)},
	} {
		t.Run(c.name, func(t *testing.T) {
			info := syscall.Sysinfo_t{
				Loads: [3]uint32{0, 65536, ^uint32(0)}, Unit: c.unit,
				Bufferram: c.value, Totalswap: c.value, Freeswap: c.value,
			}
			var output bytes.Buffer
			if err := writeSysinfo(&output, &info); err != nil {
				t.Fatal(err)
			}
			var fields map[string]json.RawMessage
			if err := json.Unmarshal(output.Bytes(), &fields); err != nil {
				t.Fatal(err)
			}
			if len(fields) != 6 || !bytes.HasSuffix(output.Bytes(), []byte("\n")) {
				t.Fatalf("expected six fields and trailing newline: %s", output.Bytes())
			}
			for key, expected := range map[string]uint64{
				"word_bits": 32, "mem_unit": uint64(c.unit),
				"bufferram": uint64(c.value) * uint64(c.unit),
				"totalswap": uint64(c.value) * uint64(c.unit),
				"freeswap":  uint64(c.value) * uint64(c.unit),
			} {
				var actual uint64
				if err := json.Unmarshal(fields[key], &actual); err != nil || actual != expected {
					t.Fatalf("%s: got %s, expected %d (%v)", key, fields[key], expected, err)
				}
			}
			var loads [3]uint32
			if err := json.Unmarshal(fields["loads_raw"], &loads); err != nil || loads != info.Loads {
				t.Fatalf("raw loads: %s (%v)", fields["loads_raw"], err)
			}
		})
	}
}
