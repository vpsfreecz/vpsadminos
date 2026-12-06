'use strict';

const os = require('node:os');
const v8 = require('node:v8');
const { PerformanceObserver } = require('node:perf_hooks');
const { Worker, isMainThread, parentPort, workerData } = require('node:worker_threads');

// Explicit JS Workers are workload policy; V8/libuv helper pools keep defaults.
const workers = 2;
const rounds = 32;
const blockBytes = 1024 * 1024;
const pageBytes = 4096;
const elements = 131072;
const iterations = 250000;

function observations() {
  return {
    version: process.versions.node,
    v8_version: process.versions.v8,
    uv_version: process.versions.uv,
    cpu_count: os.availableParallelism(),
    cpus_length: os.cpus().length,
    total_memory: os.totalmem(),
    constrained_memory: process.constrainedMemory(),
    available_memory: process.availableMemory(),
    heap_size_limit: v8.getHeapStatistics().heap_size_limit,
    heap_statistics: v8.getHeapStatistics(),
    memory_usage: process.memoryUsage(),
  };
}

const nextTurn = () => new Promise((resolve) => setImmediate(resolve));

async function work(id) {
  const ring = [];
  let checksum = 0;
  let collections = 0;
  const observer = new PerformanceObserver((list) => {
    collections += list.getEntries().length;
  });
  observer.observe({ entryTypes: ['gc'] });

  for (let round = 0; round < rounds; round++) {
    // Touch every external payload page as well as an ordinary V8-managed
    // double array. ArrayBuffer-only allocation would miss the JS heap path.
    const block = new Uint8Array(blockBytes);
    for (let page = 0; page < blockBytes / pageBytes; page++) {
      block[page * pageBytes] = ((id + 1) * 17 + round + page) % 251 + 1;
      checksum += block[page * pageBytes];
    }
    const heap = new Array(elements).fill(0.5);
    for (let i = 0; i < elements; i++) heap[i] = i + round + id + 0.5;
    ring[round % 2] = { block, heap };
    checksum += heap[0] + heap[elements - 1];
    await nextTurn();
  }
  for (let i = 1; i <= iterations; i++) checksum += i * (id + 1);
  // GC observer notifications are asynchronous. Drain turns without forcing a
  // collection or enabling --expose-gc in the default process.
  await nextTurn();
  await nextTurn();
  observer.disconnect();
  if (ring.length !== 2 || ring[0].block.byteLength !== blockBytes) {
    throw new Error('allocation ring was not retained');
  }
  return {
    ...observations(),
    checksum,
    allocated_bytes: rounds * (blockBytes + elements * 8),
    heap_elements: rounds * elements,
    gc_collections: collections,
    completed: true,
  };
}

async function main() {
  if (!isMainThread) {
    parentPort.postMessage({ ready: true });
    parentPort.once('message', async () => {
      try {
        parentPort.postMessage(await work(workerData.id));
      } catch (error) {
        console.error(error);
        process.exitCode = 1;
      }
    });
    return;
  }

  const before = observations();
  const pool = [];
  const ready = [];
  const results = [];
  try {
    for (let id = 0; id < workers; id++) {
      const worker = new Worker(__filename, { workerData: { id } });
      pool.push(worker);
      let result;
      ready.push(new Promise((resolve) => {
        worker.once('message', resolve);
      }));
      results.push(new Promise((resolve, reject) => {
        worker.on('message', (message) => {
          if (!message.ready) result = message;
        });
        worker.on('error', reject);
        worker.on('exit', (code) => {
          if (code !== 0 || !result) {
            reject(new Error(`Worker ${id} exited with ${code} without a complete result`));
          } else {
            resolve(result);
          }
        });
      }));
    }
    // Install rejection handlers before awaiting readiness, so an early Worker
    // startup failure also rejects this operation instead of an unhandled promise.
    const finished = Promise.all(results);
    await Promise.race([Promise.all(ready), finished]);
    for (const worker of pool) worker.postMessage({ start: true });
    const workResults = await finished;
    console.log(JSON.stringify({
      runtime: 'node',
      ...before,
      exec_path: process.execPath,
      exec_argv: process.execArgv,
      node_options: process.env.NODE_OPTIONS || '',
      uv_threadpool_size: process.env.UV_THREADPOOL_SIZE || '',
      workers,
      rounds,
      allocated_bytes: workResults.reduce((sum, result) => sum + result.allocated_bytes, 0),
      checksum: workResults.reduce((sum, result) => sum + result.checksum, 0),
      gc_collections: workResults.reduce((sum, result) => sum + result.gc_collections, 0),
      worker_results: workResults,
      memory_after: process.memoryUsage(),
      completed: workResults.every((result) => result.completed),
    }));
  } finally {
    await Promise.all(pool.map((worker) => worker.terminate()));
  }
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
