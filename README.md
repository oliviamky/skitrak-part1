# CS6650 Assignment 1 — SkiTrak

## Project Overview

SkiTrak is a Java-based client-server system developed for CS6650 Distributed Systems Assignment 1. The project simulates ski lift swipe events, sends concurrent HTTP POST requests to a server deployed on AWS EC2, and receives synthetic leaderboard updates through persistent WebSocket connections.

The main objective is to evaluate HTTP ingest throughput, request latency, concurrency, and WebSocket push latency under different client thread configurations.

## Architecture
![a1_architecture_v2.png](a1_architecture_v2.png)


**Server** (one WAR on Apache Tomcat 9)
- `SkierServlet`: `POST /skiers/...` validates the path and JSON body and returns 201. Nothing is aggregated or stored. `GET /health` is the health check. Servlet I/O is synchronous and blocking.
- `LeaderboardEndpoint`: WebSocket `/leaderboard/{resortID}`. One scheduler thread pushes a synthetic leaderboard every 500 ms.

**Client** (`client-part1` basic metrics, `client-part2` detailed metrics and CSV)
- One producer thread generates 500,000 swipes into a `ConcurrentLinkedQueue`, and N senders consume it.
- Warmup: 32 senders x 1,000 requests. Main phase: the remaining 468,000 (default N = 300).
- Pooled keep-alive connections, up to 5 retries with exponential backoff, and 10 WebSocket subscribers (one per resort).
- Two modes, chosen by an optional last argument (default `sync`), e.g. `-Dexec.args="<SERVER_IP> 500 async"`:
  - `sync` (`IngestPath`, HttpClient 4.5): one blocking thread per sender.
  - `async` (`IngestPath2`, HttpClient 5 + `CompletableFuture`): non-blocking, one request in flight per sender, few I/O threads.

## Test Machines

| Role | Machine |
|---|---|
| Local client | MacBook Pro |
| EC2 server | t3.micro, Amazon Linux 2023, Tomcat 9.0.125, us-east-2 |
| EC2 client | t3.micro, Amazon Linux 2023, Java 11 (Corretto), `-Xmx600m`, us-east-2 |

The assignment asks for us-west-2; the current AWS account is restricted to us-east-2.

## Results

All runs finished with 0 failed requests. Each row is a single run. Throughput is in req/s, latency (main phase) in ms.

### Local: client on the MacBook Pro

| Server | Mode | Senders | Warmup | Main | Mean | p95 | p99 |
|---|---|---|---|---|---|---|---|
| us-west-2, earlier client version (see `results/`) | sync | 300 | 2,439 | 9,579 | 31.2 | 36 | 55 |


The two us-east-2 rows are computed from the exported CSV files and were taken before the latest client change. Here the network limits throughput (about 66 ms round trip; 300 / 0.096 s is about 3,100 req/s).

### EC2: client instance to server private IP

| Client version | Mode | Senders | Warmup | Main | Mean | p95 | p99 |
|---|---|---|---|---|---|---|---|
| after change | async | 500 | 6,046 | 20,365 | 24.2 | 46 | 97 |
| after change | sync | 500 | 9,009 | 19,100 | 24.0 | 195 | 365 |
| thread pool + CompletableFuture, run 1 | sync | 500 | 6,852 | 20,938 | 22.6 | 117 | 202 |
| thread pool + CompletableFuture, run 2 | sync | 500 | 8,969 | 20,189 | 22.9 | 141 | 308 |

In the last two rows, the sync senders changed from manually created threads (`new Thread` + `CountDownLatch`) to `Executors.newFixedThreadPool(N)` + `CompletableFuture.runAsync`, and the queue changed from `ConcurrentLinkedQueue` to `LinkedBlockingQueue`. Each sender still sends blocking requests, one at a time.

- One request takes about 1 ms on a reused connection (measured with `curl`).
- Throughput levels off near 20,000 req/s. `vmstat` (before the change) showed the client CPU 85-99% busy and the server 10-35% idle, so the client is the bottleneck.


## Running the Project
### 1. Deploy the Server

Build the WAR file
```bash
cd Server
mvn clean package
```

Upload the WAR file to EC2
```bash
scp -i <PEM_KEY_PATH> \
target/ski-servlet-1.0-SNAPSHOT.war \
ec2-user@<EC2_PUBLIC_IP>:/tmp/
```
Replace <PEM_KEY_PATH> with key path & <EC2_PUBLIC_IP> with EC2 public IP

Connect to the EC2 instance
```bash
ssh -i <PEM_KEY_PATH> ec2-user@<EC2_PUBLIC_IP>
```

Deploy the WAR file to Tomcat
Copy the uploaded WAR file into Tomcat's deployment directory, renaming it to ski-servlet.war:

```bash
sudo cp /tmp/ski-servlet-1.0-SNAPSHOT.war \
<TOMCAT_WEBAPPS_DIRECTORY>/ski-servlet.war
```

Deploy the generated WAR file to Apache Tomcat 9.

The expected application context is `/ski-servlet`.

Verify that the server is running:

```bash
curl http://<SERVER_IP>:8080/ski-servlet/health
```
Run the following commands in the Mac Terminal before executing Client Part 1 or Part 2

To ensure that clock synchronization completes successfully before running the benchmark
```bash
sudo sntp -sS time.apple.com
sntp time.apple.com
```
### 2. Run Client Part 1

Part 1 runs the multithreaded HTTP ingest workload and reports basic performance statistics.

```bash
cd ../client-part1
mvn clean compile
mvn exec:java -Dexec.mainClass=IngestPath -Dexec.args="<SERVER_IP> 300"
```

### 3. Run Client Part 2

Part 2 extends the client with detailed HTTP latency measurements, per-resort throughput, WebSocket push latency, and CSV exports.

```bash
cd ../client-part2
mvn clean compile
mvn exec:java -Dexec.mainClass=IngestPath -Dexec.args="<SERVER_IP> 300"
```

Replace `<SERVER_IP>` with the public IP address of the running EC2 instance.

The first argument specifies the server IP address, and the optional second argument specifies the number of sender threads for the main phase. The default is 300 threads. The selected thread count must divide 468,000 evenly.
