package com.example.redisdemo;

import java.time.Duration;
import java.util.List;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.context.SmartLifecycle;
import org.springframework.core.NestedExceptionUtils;
import org.springframework.dao.DataAccessException;
import org.springframework.data.domain.Range;
import org.springframework.data.redis.connection.stream.Consumer;
import org.springframework.data.redis.connection.stream.MapRecord;
import org.springframework.data.redis.connection.stream.PendingMessage;
import org.springframework.data.redis.connection.stream.ReadOffset;
import org.springframework.data.redis.connection.stream.RecordId;
import org.springframework.data.redis.connection.stream.StreamOffset;
import org.springframework.data.redis.connection.stream.StreamReadOptions;
import org.springframework.data.redis.core.StreamOperations;
import org.springframework.data.redis.core.StringRedisTemplate;
import org.springframework.stereotype.Component;

/** Consumes the stream as part of a consumer group. Any Redis error, including a failover, is retried forever. */
@Component
class StreamConsumer implements SmartLifecycle {

    private static final Logger log = LoggerFactory.getLogger(StreamConsumer.class);
    private static final int BATCH = 100;

    private final StreamOperations<String, Object, Object> stream;
    private final MessageService messages;
    private final DemoProperties props;
    private volatile boolean running;
    private Thread thread;

    StreamConsumer(StringRedisTemplate redis, MessageService messages, DemoProperties props) {
        this.stream = redis.opsForStream();
        this.messages = messages;
        this.props = props;
    }

    @Override
    public void start() {
        running = true;
        thread = Thread.ofPlatform().name("stream-consumer").start(this::run);
    }

    private void run() {
        boolean healthy = false;
        long nextClaim = 0;
        while (running) {
            try {
                if (!healthy) {
                    ensureGroup();
                    healthy = true;
                    log.info("Consuming {} as {}/{}", props.stream(), props.group(), props.consumerName());
                }
                if (System.nanoTime() - nextClaim >= 0) {
                    claimAbandoned();
                    nextClaim = System.nanoTime() + props.claimIdle().toNanos();
                }
                handle(stream.read(Consumer.from(props.group(), props.consumerName()),
                        StreamReadOptions.empty().count(BATCH).block(props.pollBlock()),
                        StreamOffset.create(props.stream(), ReadOffset.lastConsumed())));
            } catch (RuntimeException e) {
                if (!running) {
                    return;
                }
                if (healthy) {
                    log.warn("Redis unavailable, retrying every second: {}", rootMessage(e));
                }
                healthy = false;
                nextClaim = 0;
                pause();
            }
        }
    }

    private void ensureGroup() {
        try {
            stream.createGroup(props.stream(), ReadOffset.from("0"), props.group());
        } catch (DataAccessException e) {
            if (!rootMessage(e).contains("BUSYGROUP")) {   // BUSYGROUP = already exists
                throw e;
            }
        }
    }

    /** Messages read by a pod that died, or by us just before a failover, are still pending: take them over. */
    private void claimAbandoned() {
        Duration idle = props.claimIdle();
        RecordId[] ids = stream.pending(props.stream(), props.group(), Range.unbounded(), BATCH).stream()
                .filter(p -> p.getElapsedTimeSinceLastDelivery().compareTo(idle) >= 0)
                .map(PendingMessage::getId)
                .toArray(RecordId[]::new);
        if (ids.length > 0) {
            log.info("Taking over {} unacknowledged message(s)", ids.length);
            handle(stream.claim(props.stream(), props.group(), props.consumerName(), idle, ids));
        }
    }

    private void handle(List<MapRecord<String, Object, Object>> records) {
        if (records != null) {
            records.forEach(r -> messages.complete(Message.from(r.getId().getValue(), r.getValue())));
        }
    }

    private static String rootMessage(Throwable e) {
        return String.valueOf(NestedExceptionUtils.getMostSpecificCause(e).getMessage());
    }

    private static void pause() {
        try {
            Thread.sleep(1000);
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        }
    }

    @Override
    public void stop() {
        running = false;
        try {
            thread.join(props.pollBlock().plusSeconds(3));   // let the current batch finish
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        }
    }

    @Override
    public boolean isRunning() {
        return running;
    }
}
