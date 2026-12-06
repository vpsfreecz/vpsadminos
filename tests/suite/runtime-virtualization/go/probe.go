package main

import (
	"encoding/json"
	"fmt"
	"os"
	"runtime"
	"runtime/debug"
	"sync"
)

// Two goroutines retain at most 8MiB of payload while touching 128MiB in total.
const (
	workers    = 2
	rounds     = 64
	blockBytes = 1 << 20
	pageBytes  = 4096
	ringSize   = 4
	iterations = 250000
)

type workResult struct {
	checksum uint64
	bytes    uint64
}

func work(id int, ready *sync.WaitGroup, start <-chan struct{}, results chan<- workResult) {
	var ring [ringSize][]byte
	var checksum uint64
	ready.Done()
	<-start

	for round := 0; round < rounds; round++ {
		block := make([]byte, blockBytes)
		for page := 0; page < blockBytes/pageBytes; page++ {
			block[page*pageBytes] = byte(((id+1)*17+round+page)%251 + 1)
			checksum += uint64(block[page*pageBytes])
		}
		ring[round%ringSize] = block
	}
	for i := 1; i <= iterations; i++ {
		checksum += uint64(i * (id + 1))
	}
	runtime.KeepAlive(ring)
	results <- workResult{checksum: checksum, bytes: rounds * blockBytes}
}

func main() {
	info, ok := debug.ReadBuildInfo()
	if !ok {
		fmt.Fprintln(os.Stderr, "Go build information is unavailable")
		os.Exit(1)
	}
	var before, afterWork, afterGC runtime.MemStats
	runtime.ReadMemStats(&before)
	ready := &sync.WaitGroup{}
	ready.Add(workers)
	start := make(chan struct{})
	results := make(chan workResult, workers)
	for worker := 0; worker < workers; worker++ {
		go work(worker, ready, start, results)
	}
	ready.Wait()
	close(start)

	var checksum, allocated uint64
	for worker := 0; worker < workers; worker++ {
		result := <-results
		checksum += result.checksum
		allocated += result.bytes
	}
	// Separate automatic workload collections from this explicit GC control.
	runtime.ReadMemStats(&afterWork)
	runtime.GC()
	runtime.ReadMemStats(&afterGC)
	result := map[string]any{
		"runtime":             "go",
		"version":             runtime.Version(),
		"build_version":       info.GoVersion,
		"build_settings":      info.Settings,
		"cpu_count":           runtime.NumCPU(),
		"gomaxprocs":          runtime.GOMAXPROCS(0),
		"memory_limit":        debug.SetMemoryLimit(-1),
		"gc_percent":          os.Getenv("GOGC"),
		"gomaxprocs_override": os.Getenv("GOMAXPROCS"),
		"memory_override":     os.Getenv("GOMEMLIMIT"),
		"godebug":             os.Getenv("GODEBUG"),
		"workers":             workers,
		"rounds":              rounds,
		"allocated_bytes":     allocated,
		"checksum":            checksum,
		"gc_before":           before.NumGC,
		"gc_after_work":       afterWork.NumGC,
		"gc_after_forced":     afterGC.NumGC,
		"heap_allocated":      afterWork.HeapAlloc,
		"heap_sys":            afterWork.HeapSys,
		"heap_released":       afterWork.HeapReleased,
		"total_allocated":     afterWork.TotalAlloc - before.TotalAlloc,
		"goroutines":          runtime.NumGoroutine(),
		"completed":           true,
	}
	if err := json.NewEncoder(os.Stdout).Encode(result); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
