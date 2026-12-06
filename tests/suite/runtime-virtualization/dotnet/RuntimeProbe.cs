using System;
using System.Diagnostics;
using System.Runtime;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;

internal static class RuntimeProbe
{
  private const int Iterations = 128;
  private const int PageSize = 4096;
  private const long PayloadBytes = Iterations * (8L * 65536 + 131072);
  private const long ExpectedChecksum = 1320960;

  public static int Main()
  {
    try
    {
      Console.Error.WriteLine("CoreCLR probe: entered Main; starting default Parallel.For workload");
      using Process process = Process.GetCurrentProcess();
      int threadsBefore = process.Threads.Count;
      int gcBefore = GC.CollectionCount(2);
      byte[][] retained = new byte[16][];
      long checksum = 0;
      int completedIterations = 0;
      int active = 0;
      int maxParallelism = 0;
      long allocatedBefore = GC.GetTotalAllocatedBytes(true);

      // Do not cap the runtime's CPU, GC heap or ThreadPool configuration. The
      // fixed amount of work bounds allocation while leaving default scheduling.
      Parallel.For(0, Iterations, iteration =>
      {
        int parallelism = Interlocked.Increment(ref active);
        int previous;
        do
        {
          previous = Volatile.Read(ref maxParallelism);
          if (parallelism <= previous)
            break;
        }
        while (Interlocked.CompareExchange(ref maxParallelism, parallelism, previous) != previous);

        byte[][] blocks = new byte[9][];
        long localChecksum = 0;
        for (int block = 0; block < blocks.Length; block++)
        {
          byte[] bytes = new byte[block == 8 ? 131072 : 65536];
          blocks[block] = bytes;
          for (int offset = 0; offset < bytes.Length; offset += PageSize)
          {
            bytes[offset] = (byte)(iteration + 1);
            localChecksum += bytes[offset];
          }
        }

        Interlocked.Exchange(ref retained[iteration % retained.Length], blocks[8]);
        Interlocked.Add(ref checksum, localChecksum);
        Interlocked.Increment(ref completedIterations);
        GC.KeepAlive(blocks);
        Interlocked.Decrement(ref active);
      });

      Console.Error.WriteLine("CoreCLR probe: parallel allocation complete; forcing full collections");
      GC.Collect(2, GCCollectionMode.Forced, true, true);
      GC.WaitForPendingFinalizers();
      GC.Collect(2, GCCollectionMode.Forced, true, true);
      GCMemoryInfo memory = GC.GetGCMemoryInfo();
      long allocatedBytes = GC.GetTotalAllocatedBytes(true) - allocatedBefore;
      int fullCollections = GC.CollectionCount(2) - gcBefore;
      process.Refresh();

      if (completedIterations != Iterations || checksum != ExpectedChecksum ||
          allocatedBytes < PayloadBytes || fullCollections < 2)
      {
        throw new InvalidOperationException("CoreCLR workload did not complete its allocation/checksum/full-GC contract");
      }

      Console.WriteLine(JsonSerializer.Serialize(new
      {
        runtime = "dotnet",
        version = Environment.Version.ToString(),
        framework_description = RuntimeInformation.FrameworkDescription,
        cpu_count = Environment.ProcessorCount,
        server_gc = GCSettings.IsServerGC,
        allocated_bytes = allocatedBytes,
        payload_bytes = PayloadBytes,
        checksum,
        completed = true,
        completed_iterations = completedIterations,
        max_parallelism = maxParallelism,
        full_collections = fullCollections,
        gc_index = memory.Index,
        gc_generation = memory.Generation,
        gc_budget_bytes = memory.TotalAvailableMemoryBytes,
        gc_heap_bytes = memory.HeapSizeBytes,
        gc_committed_bytes = memory.TotalCommittedBytes,
        gc_memory_load_bytes = memory.MemoryLoadBytes,
        gc_high_memory_load_threshold_bytes = memory.HighMemoryLoadThresholdBytes,
        process_threads_before = threadsBefore,
        process_threads_after = process.Threads.Count,
        working_set_bytes = process.WorkingSet64,
        thread_pool_threads = ThreadPool.ThreadCount,
        thread_pool_completed_items = ThreadPool.CompletedWorkItemCount,
        thread_pool_pending_items = ThreadPool.PendingWorkItemCount
      }));
      GC.KeepAlive(retained);
      return 0;
    }
    catch (Exception exception)
    {
      Console.Error.WriteLine(exception);
      return 1;
    }
  }
}
