import model.SwipeGen;
import org.apache.hc.client5.http.async.methods.SimpleHttpRequest;
import org.apache.hc.client5.http.async.methods.SimpleHttpResponse;
import org.apache.hc.client5.http.async.methods.SimpleRequestBuilder;
import org.apache.hc.client5.http.config.ConnectionConfig;
import org.apache.hc.client5.http.config.RequestConfig;
import org.apache.hc.client5.http.config.TlsConfig;
import org.apache.hc.client5.http.impl.async.CloseableHttpAsyncClient;
import org.apache.hc.client5.http.impl.async.HttpAsyncClients;
import org.apache.hc.client5.http.impl.nio.PoolingAsyncClientConnectionManager;
import org.apache.hc.client5.http.impl.nio.PoolingAsyncClientConnectionManagerBuilder;
import org.apache.hc.core5.concurrent.FutureCallback;
import org.apache.hc.core5.http.ContentType;
import org.apache.hc.core5.http2.HttpVersionPolicy;
import org.apache.hc.core5.util.Timeout;
import util.ClientConfig;
import util.RequestMetric;
import util.Stats;
import java.io.IOException;
import java.io.InterruptedIOException;
import java.util.*;
import java.util.concurrent.*;
import java.util.concurrent.atomic.*;

/**
 * Asynchronous + non-blocking version of IngestPath.
 *
 * A "sender" is not a thread. It is a chain of CompletableFutures that has at most one request in flight
 * and starts the next one when the previous one finishes, so N senders means N concurrent requests.
 * The network I/O runs on the client's few I/O reactor threads.
 */
public class IngestPath2 {
    private static final int seasonId = 2026;
    private static final int dayId = 1;
    private static final int MAX_RETRIES = 5;
    private static final int RESORT_SIZE = 10;
    private static final int STATUS_CODE_SUCCESS = 201;
    private static final int WARMUP_SENDERS = 32;
    private static final int WARMUP_POSTS = 1000;
    private static final int SKIER_ID_MAX = 100000;
    private static final int RESORT_ID_MAX = 10;
    private static final int LIFT_ID_MAX = 40;
    private static final int TIME_MAX = 360;
    private static final int DEFAULT_DELAY = 100;
    private static final int DELAY_MULTIPLIER = 2;
    private static final int MAX_TIMEOUT_TIME = 10000;
    private static final int EMPTY_QUEUE_DELAY = 1;
    private static final Random rand = new Random();
    private static final String[][] cachedJson = new String[361][41];
    static{
        for(int i = 1; i <= 360; i++){
            for(int j = 1; j <= 40; j++){
                cachedJson[i][j] = "{\"time\":" + i + ",\"liftID\":" + j + "}";
            }
        }
    }

    public static void main(String[] args) throws Exception {
        ClientConfig config;
        try{
            config = ClientConfig.fromArgs(args);
        } catch (IllegalArgumentException e){
            System.err.println(e.getMessage());
            return;
        }
        System.out.println("Mode: asynchronous + non-blocking");
        int maxConnections = config.MAIN_THREADS;
        Timeout timeout = Timeout.ofMilliseconds(MAX_TIMEOUT_TIME);
        PoolingAsyncClientConnectionManager pool = PoolingAsyncClientConnectionManagerBuilder.create()
                .setMaxConnTotal(maxConnections)
                .setMaxConnPerRoute(maxConnections)
                .setDefaultConnectionConfig(ConnectionConfig.custom()
                        .setConnectTimeout(timeout)
                        .setSocketTimeout(timeout)
                        .build())
                .setDefaultTlsConfig(TlsConfig.custom()
                        .setVersionPolicy(HttpVersionPolicy.FORCE_HTTP_1)
                        .build())
                .build();
        RequestConfig requestConfig = RequestConfig.custom()
                .setResponseTimeout(timeout)
                .setConnectionRequestTimeout(timeout)
                .build();
        try (CloseableHttpAsyncClient client = HttpAsyncClients.custom()
                .setConnectionManager(pool)
                .setDefaultRequestConfig(requestConfig)
                .disableAutomaticRetries()
                .disableCookieManagement()
                .disableAuthCaching()
                .disableRedirectHandling()
                .build()) {
            client.start();
            LeaderboardSubscriber[] subscriber = new LeaderboardSubscriber[RESORT_SIZE];
            long warmUpTime, totalTime;
            try {
                for (int i = 0; i < RESORT_SIZE; i++) {
                    subscriber[i] = new LeaderboardSubscriber();
                    subscriber[i].connect(config.WS_BASE_URL,i + 1);
                }
                long start = System.currentTimeMillis();
                run(client, WARMUP_SENDERS, WARMUP_POSTS, "async_warmup_metric.csv", config.HTTP_BASE_URL);
                warmUpTime = System.currentTimeMillis() - start;
                run(client, config.MAIN_THREADS, config.MAIN_POSTS, "async_main_metrics.csv", config.HTTP_BASE_URL);
                totalTime = System.currentTimeMillis() - start;
            } finally {
                for (LeaderboardSubscriber s : subscriber) {
                    if (s != null) {
                        s.disconnect();
                    }
                }
            }
            int totalUpdates = 0, connectionCount = 0, reconnCount = 0;
            long time = 0;
            List<Long> allPushLatencies = new ArrayList<>();
            for (int i = 0; i < RESORT_SIZE; i++) {
                LeaderboardSubscriber s = subscriber[i];
                int count = s.getMessageCount();
                int conn = s.getConnectionCount();
                int reconn = s.getReconnectionCount();
                long currTime = s.getTime();
                connectionCount += conn;
                reconnCount += reconn;
                System.out.println("Resort " + (i + 1) + " got " + count + " leaderboard updates, " + "connected: "
                        + conn + ", reconnected: " + reconn + ", time for connection is " + currTime + " ms");
                List<Long> resortLatencies = s.getLatencies();
                Stats.printPushLatency(resortLatencies);
                allPushLatencies.addAll(resortLatencies);
                totalUpdates += count;
                time += currTime;
            }
            System.out.println("Overall WebSocket Push Latency:");
            Stats.printPushLatency(allPushLatencies);
            System.out.println("For the HTTP ingest Swipe POST:");
            System.out.println("The WarmUp runtime is " + warmUpTime + " ms.");
            System.out.println("Total wall-clock runtime is " + totalTime + " ms.");
            System.out.println("For WebSocket subscribe:");
            System.out.println("Leaderboard received " + totalUpdates + " updates in total, "
                    + "the total number of connected is " + connectionCount + ", total number of reconnected is "
                    + reconnCount + ".");
            System.out.println("And total time for connection establish is " + time + " ms.\n");
        }
    }

    /** State shared by all senders in one phase. */
    private static final class Phase {
        final CloseableHttpAsyncClient client;
        final String url;
        final ExecutorService callbacks;
        final CountDownLatch sendersDown;
        final ConcurrentLinkedQueue<SwipeGen> queue = new ConcurrentLinkedQueue<>();
        final AtomicInteger success = new AtomicInteger(0);
        final AtomicInteger failed = new AtomicInteger(0);
        final AtomicInteger waited = new AtomicInteger(0);
        final AtomicInteger generatedCount = new AtomicInteger(0);
        final AtomicLong firstConsumedTime = new AtomicLong(0);
        final AtomicLong producerFinishedTime = new AtomicLong(0);
        final AtomicBoolean producerDone = new AtomicBoolean(false);
        final AtomicReference<Throwable> producerError = new AtomicReference<>();
        final LongAdder totalAttempts = new LongAdder();
        final LongAdder connectionResets = new LongAdder();
        final LongAdder readTimeouts = new LongAdder();
        final LongAdder otherIOErrors = new LongAdder();
        final LongAdder retriedRequests = new LongAdder();

        Phase(CloseableHttpAsyncClient client, String url, ExecutorService callbacks, int senders) {
            this.client = client;
            this.url = url;
            this.callbacks = callbacks;
            this.sendersDown = new CountDownLatch(senders);
        }
    }

    private static void run(CloseableHttpAsyncClient client, int numSenders, int numPosts, String fileName,
                            String url) throws InterruptedException{
        // Small fixed pool that starts the senders and runs retries; it never waits on the network.
        ExecutorService callbacks = Executors.newFixedThreadPool(Runtime.getRuntime().availableProcessors());
        Phase phase = new Phase(client, url, callbacks, numSenders);
        // One list per sender. A sender has one request in flight at a time, so its list needs no lock.
        List<List<RequestMetric>> metrics = new ArrayList<>(numSenders);
        for(int i = 0; i < numSenders; i++){
            metrics.add(new ArrayList<>(numPosts));
        }

        int totalPosts = numSenders * numPosts;
        CountDownLatch startGate = new CountDownLatch(1);

        Thread producer = new Thread(() -> {
            try{
                startGate.await();
                long genStart = System.currentTimeMillis();
                for(int i = 0; i < totalPosts; i++){
                    phase.queue.offer(randomGen());
                    phase.generatedCount.incrementAndGet();
                }
                long genTime = System.currentTimeMillis() - genStart;
                System.out.println("\nSwipe Generation time: " + genTime + "ms");
            } catch (InterruptedException e) {
                phase.producerError.set(e);
                Thread.currentThread().interrupt();
            } catch (RuntimeException e) {
                phase.producerError.set(e);
            } finally {
                phase.producerFinishedTime.set(System.nanoTime());
                phase.producerDone.set(true);
            }
        });
        producer.start();

        try {
            long sendStart = System.currentTimeMillis();
            startGate.countDown();
            for (int i = 0; i < numSenders; i++) {
                List<RequestMetric> localMetrics = metrics.get(i);
                callbacks.execute(() -> sendNext(phase, localMetrics, numPosts));
            }
            producer.join();
            System.out.println("Generated events count is " + phase.generatedCount.get());
            phase.sendersDown.await();
            boolean overlapped = phase.firstConsumedTime.get() > 0
                    && phase.firstConsumedTime.get() < phase.producerFinishedTime.get();
            System.out.println("Producer-Consumer overlap observed: " + overlapped);

            if(phase.producerError.get() != null){
                throw new IllegalStateException("Producer failed to generate all swipe events",
                        phase.producerError.get());
            }
            if(phase.generatedCount.get() != totalPosts){
                throw new IllegalStateException("Expected " + totalPosts +
                        " posts, but generated " + phase.generatedCount.get());
            }

            int accounted = phase.success.get() + phase.failed.get();
            if(accounted != totalPosts){
                throw new IllegalStateException("Incomplete benchmark: expected " + totalPosts
                        + " requests, but processed " + accounted);
            }

            long elapsed = System.currentTimeMillis() - sendStart;
            System.out.printf("Concurrent ingest phase throughput: %.2f req/s%n",
                    (double) totalPosts * 1000 / elapsed);

            List<RequestMetric> allMetrics = new ArrayList<>(totalPosts);
            for(List<RequestMetric> i:metrics){
                allMetrics.addAll(i);
            }
            Stats.printHttpLatency(allMetrics);
            Stats.printThroughputPerResort(allMetrics, elapsed, RESORT_SIZE);
            System.out.println("\n" + totalPosts + " post across " + numSenders +
                    " async senders in " + elapsed + " ms (" + (totalPosts * 1000L / elapsed) + " msg/s)\n");
            System.out.println("HTTP attempts recorded " + allMetrics.size() + " posts.");
            Stats.exportCsv(allMetrics, fileName);
            if (fileName.equals("async_main_metrics.csv")) {
                Stats.exportThroughputBuckets(allMetrics, sendStart, "async_throughput_10s.csv");
            }
        } catch (IOException e) {
            throw new RuntimeException(e);
        } finally {
            callbacks.shutdown();
        }
        System.out.println("For " + numSenders + " async senders, successfully sent out " + phase.success.get() +
                " SWIPE posts, number of failed SWIPE posts is " + phase.failed.get()
                + ". Waited for " + phase.waited.get());
        System.out.println("\nHTTP Reliability Summary:");
        System.out.print("Total logical requests: " + totalPosts + ". Actual HTTP attempts: "
                + phase.totalAttempts.sum() + ". Connection resets: " + phase.connectionResets.sum()
                + ". Timeout errors: " + phase.readTimeouts.sum() + ". Other IO errors: " + phase.otherIOErrors.sum()
                + ". Retried logical requests: " + phase.retriedRequests.sum() + "\n");
        System.out.println("Final successful requests: " + phase.success.get() +
                ", Final failed requests: " + phase.failed.get() + "\n");
    }

    /** Sends one swipe for this sender and, when it completes, schedules the next one. */
    private static void sendNext(Phase phase, List<RequestMetric> metrics, int remaining) {
        if (remaining == 0) {
            phase.sendersDown.countDown();
            return;
        }
        // Read the flag before polling, so an empty queue after "done" really means nothing is left.
        boolean done = phase.producerDone.get();
        SwipeGen swipe = phase.queue.poll();
        if (swipe == null) {
            if (done) {
                System.err.println(phase.producerError.get() != null
                        ? "Producer failed: " + phase.producerError.get()
                        : "Producer finished, but expected swipe is missing.");
                phase.sendersDown.countDown();
                return;
            }
            // Try again shortly without holding a thread.
            phase.waited.incrementAndGet();
            later(phase, EMPTY_QUEUE_DELAY, () -> sendNext(phase, metrics, remaining));
            return;
        }
        phase.firstConsumedTime.compareAndSet(0, System.nanoTime());
        SimpleHttpRequest post = SimpleRequestBuilder.post(urlGen(swipe, phase.url))
                .setBody(cachedJson[swipe.getTime()][swipe.getLiftID()], ContentType.APPLICATION_JSON)
                .build();
        CompletableFuture<Boolean> result = new CompletableFuture<>();
        // Attached before the request starts, so it runs on whichever thread completes the request.
        result.whenComplete((sent, error) -> {
            if (error == null && sent) {
                phase.success.incrementAndGet();
                // Success arrives on an I/O thread. Start the next request there, without a thread switch.
                // sendNext only hands the request to the client, so the stack does not grow.
                sendNext(phase, metrics, remaining - 1);
            } else {
                phase.failed.incrementAndGet();
                // A failure can be reported from inside execute(), so hop threads to avoid recursion.
                phase.callbacks.execute(() -> sendNext(phase, metrics, remaining - 1));
            }
        });
        attempt(phase, post, metrics, swipe.getResortID(), 0, DEFAULT_DELAY, result);
    }

    /** One HTTP attempt, retried with exponential backoff. No thread sleeps while waiting. */
    private static void attempt(Phase phase, SimpleHttpRequest post, List<RequestMetric> metrics, int resortId,
                                int retryNumber, int delay, CompletableFuture<Boolean> result) {
        if (retryNumber == 1) {
            phase.retriedRequests.increment();
        }
        long start = System.currentTimeMillis();
        phase.totalAttempts.increment();
        send(phase.client, post).whenComplete((statusCode, error) -> {
            if (error == null) {
                long latency = System.currentTimeMillis() - start;
                metrics.add(new RequestMetric(start, latency, statusCode, resortId));
                if (statusCode == STATUS_CODE_SUCCESS) {
                    result.complete(true);
                    return;
                }
            } else {
                String message = String.valueOf(error.getMessage()).toLowerCase(Locale.ROOT);
                if(message.contains("connection reset")) phase.connectionResets.increment();
                else if(error instanceof InterruptedIOException || message.contains("timeout"))
                    phase.readTimeouts.increment();
                else phase.otherIOErrors.increment();
            }
            if (retryNumber < MAX_RETRIES) {
                later(phase, delay, () -> attempt(phase, post, metrics, resortId, retryNumber + 1,
                        delay * DELAY_MULTIPLIER, result));
            } else {
                result.complete(false);
            }
        });
    }

    /** Wraps the client's callback API in a CompletableFuture. */
    private static CompletableFuture<Integer> send(CloseableHttpAsyncClient client, SimpleHttpRequest post) {
        CompletableFuture<Integer> future = new CompletableFuture<>();
        try {
            client.execute(post, new FutureCallback<SimpleHttpResponse>() {
                @Override
                public void completed(SimpleHttpResponse response) {
                    future.complete(response.getCode());
                }

                @Override
                public void failed(Exception e) {
                    future.completeExceptionally(e);
                }

                @Override
                public void cancelled() {
                    future.completeExceptionally(new IOException("request cancelled"));
                }
            });
        } catch (RuntimeException e) {
            future.completeExceptionally(e);
        }
        return future;
    }

    private static void later(Phase phase, long delayMs, Runnable task) {
        CompletableFuture.delayedExecutor(delayMs, TimeUnit.MILLISECONDS, phase.callbacks).execute(task);
    }

    private static String urlGen(SwipeGen swipeGen, String url){
        return url + "/skiers/" + swipeGen.getResortID() + "/seasons/" +
                swipeGen.getSeasonID() + "/days/" + swipeGen.getDayID() + "/skiers/" +
                swipeGen.getSkierID();
    }

    private static SwipeGen randomGen(){
        //[min,max] = (max - min + 1) + min
        int skierId = rand.nextInt(SKIER_ID_MAX) + 1;
        int resortId = rand.nextInt(RESORT_ID_MAX) + 1;
        int liftId = rand.nextInt(LIFT_ID_MAX) + 1;
        int time = rand.nextInt(TIME_MAX) + 1;
        return new SwipeGen(skierId,resortId,liftId,seasonId,dayId,time);
    }
}
