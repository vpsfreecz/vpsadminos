import java.lang.management.GarbageCollectorMXBean;
import java.lang.management.ManagementFactory;
import java.lang.management.ThreadMXBean;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ForkJoinPool;

/** Standard Java APIs shared by HotSpot and the pinned Substrate VM. */
public final class RuntimeProbe {
    private static final int WORKERS = 2;
    private static final int BLOCK_BYTES = 256 * 1024;
    private static final int BLOCKS_PER_WORKER = 512;
    private static final int RING_BLOCKS = 16;
    // Keep eight MiB alive after the workers finish, including during collection.
    private static volatile byte[][][] retained;

    private static final class Worker extends Thread {
        private final int index;
        private final CountDownLatch ready;
        private final CountDownLatch start;
        private long allocated;
        private long checksum;
        private Throwable failure;

        Worker(int index, CountDownLatch ready, CountDownLatch start) {
            super("runtime-probe-" + index);
            this.index = index;
            this.ready = ready;
            this.start = start;
        }

        @Override
        public void run() {
            ready.countDown();
            try {
                start.await();
                byte[][] ring = new byte[RING_BLOCKS][];
                retained[index] = ring;
                for (int i = 0; i < BLOCKS_PER_WORKER; i++) {
                    byte[] block = new byte[BLOCK_BYTES];
                    // Touch every page, then consume the written values.
                    for (int page = 0; page < BLOCK_BYTES / 4096; page++) {
                        int offset = page * 4096;
                        block[offset] = (byte) (index * 17 + i + page);
                        checksum += block[offset] & 0xff;
                    }
                    ring[i % RING_BLOCKS] = block;
                    allocated += block.length;
                }
                for (int i = 0; i < 1_000_000; i++) {
                    checksum += (i ^ (index + 1)) & 0xffff;
                }
            } catch (Throwable e) {
                failure = e;
            }
        }
    }

    private static long collectionCount(List<GarbageCollectorMXBean> collectors) {
        long count = 0;
        for (GarbageCollectorMXBean collector : collectors) {
            long value = collector.getCollectionCount();
            if (value < 0) {
                return -1;
            }
            count += value;
        }
        return count;
    }

    public static void main(String[] args) throws Exception {
        Runtime runtime = Runtime.getRuntime();
        List<GarbageCollectorMXBean> collectors = ManagementFactory.getGarbageCollectorMXBeans();
        ThreadMXBean threads = ManagementFactory.getThreadMXBean();
        long before = collectionCount(collectors);
        long started = System.nanoTime();
        retained = new byte[WORKERS][][];
        CountDownLatch ready = new CountDownLatch(WORKERS);
        CountDownLatch start = new CountDownLatch(1);
        Worker[] workers = new Worker[WORKERS];
        for (int i = 0; i < WORKERS; i++) {
            workers[i] = new Worker(i, ready, start);
            workers[i].start();
        }
        ready.await();
        start.countDown();
        long allocated = 0;
        long checksum = 0;
        for (Worker worker : workers) {
            worker.join();
            if (worker.failure != null) {
                throw new IllegalStateException("worker failed", worker.failure);
            }
            allocated += worker.allocated;
            checksum += worker.checksum;
        }
        // The pinned collectors support this request. Report actual counters;
        // the Ruby assertion checks observed collection, not an assumed effect.
        runtime.gc();
        List<String> collectorNames = new ArrayList<>();
        for (GarbageCollectorMXBean collector : collectors) {
            collectorNames.add(collector.getName());
        }
        String imageCode = System.getProperty("org.graalvm.nativeimage.imagecode");
        Map<String, Object> result = new LinkedHashMap<>();
        result.put("runtime", "runtime".equals(imageCode) ? "native-image" : "java");
        result.put("version", System.getProperty("java.version"));
        result.put("java_feature", Runtime.version().feature());
        result.put("runtime_version", System.getProperty("java.runtime.version"));
        result.put("vm_name", System.getProperty("java.vm.name"));
        result.put("vm_version", System.getProperty("java.vm.version"));
        result.put("vendor", System.getProperty("java.vendor"));
        result.put("image_code", imageCode);
        result.put("cpu_count", runtime.availableProcessors());
        result.put("max_heap_bytes", runtime.maxMemory());
        result.put("total_heap_bytes", runtime.totalMemory());
        result.put("free_heap_bytes", runtime.freeMemory());
        result.put("gc_names", collectorNames);
        result.put("gc_collections_before", before);
        result.put("gc_collections_after", collectionCount(collectors));
        result.put("explicit_gc_requested", true);
        result.put("java_threads", threads.getThreadCount());
        result.put("java_threads_peak", threads.getPeakThreadCount());
        result.put("common_pool_parallelism", ForkJoinPool.commonPool().getParallelism());
        result.put("workers", WORKERS);
        result.put("allocated_bytes", allocated);
        result.put("checksum", checksum);
        result.put("elapsed_ns", System.nanoTime() - started);
        result.put("completed", true);
        System.out.println(json(result));
    }

    // No JSON dependency or reflective serialization in the native executable.
    private static String json(Object value) {
        if (value == null || value instanceof Number || value instanceof Boolean) {
            return String.valueOf(value);
        }
        StringBuilder out = new StringBuilder();
        if (value instanceof Map<?, ?>) {
            out.append('{');
            for (Map.Entry<?, ?> entry : ((Map<?, ?>) value).entrySet()) {
                if (out.length() > 1) {
                    out.append(',');
                }
                out.append(json(entry.getKey())).append(':').append(json(entry.getValue()));
            }
            return out.append('}').toString();
        }
        if (value instanceof List<?>) {
            out.append('[');
            for (Object item : (List<?>) value) {
                if (out.length() > 1) {
                    out.append(',');
                }
                out.append(json(item));
            }
            return out.append(']').toString();
        }
        out.append('"');
        for (char c : value.toString().toCharArray()) {
            if (c == '"' || c == '\\') {
                out.append('\\').append(c);
            } else if (c < 0x20) {
                out.append(String.format("\\u%04x", (int) c));
            } else {
                out.append(c);
            }
        }
        return out.append('"').toString();
    }
}
