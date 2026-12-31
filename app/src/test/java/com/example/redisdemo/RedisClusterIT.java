package com.example.redisdemo;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;
import static org.awaitility.Awaitility.await;

import java.time.Duration;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.UUID;
import org.junit.jupiter.api.AfterAll;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.condition.EnabledIfEnvironmentVariable;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.test.context.SpringBootTest.WebEnvironment;
import org.springframework.boot.test.web.client.TestRestTemplate;
import org.springframework.data.redis.connection.stream.Consumer;
import org.springframework.data.redis.connection.stream.ReadOffset;
import org.springframework.data.redis.connection.stream.StreamOffset;
import org.springframework.data.redis.connection.stream.StreamReadOptions;
import org.springframework.data.redis.core.RedisCallback;
import org.springframework.data.redis.core.StringRedisTemplate;
import org.springframework.http.HttpStatus;
import org.springframework.test.context.DynamicPropertyRegistry;
import org.springframework.test.context.DynamicPropertySource;

/** Runs the whole application against the real Redis named by SPRING_DATA_REDIS_HOST, using its own keys. */
@SpringBootTest(webEnvironment = WebEnvironment.RANDOM_PORT)
@EnabledIfEnvironmentVariable(named = "SPRING_DATA_REDIS_HOST", matches = ".+")
class RedisClusterIT {

    private static final String PREFIX = "it:" + UUID.randomUUID() + ":";
    private static final Duration WAIT = Duration.ofSeconds(20);
    private static StringRedisTemplate cleanup;

    @DynamicPropertySource
    static void isolatedKeys(DynamicPropertyRegistry registry) {
        registry.add("demo.stream", () -> PREFIX + "messages");
        registry.add("demo.consumed-key", () -> PREFIX + "consumed");
        registry.add("demo.live-channel", () -> PREFIX + "live");
        registry.add("demo.claim-idle", () -> "2s");
        registry.add("demo.consumer-name", () -> "it");
    }

    @Autowired TestRestTemplate http;
    @Autowired StringRedisTemplate redis;
    @Autowired MessageService messages;
    @Autowired LiveFeed live;
    @Autowired DemoProperties props;
    @Autowired StreamConsumer consumer;

    @Autowired
    void rememberForCleanup(StringRedisTemplate template) {
        cleanup = template;
    }

    @AfterAll
    static void deleteKeys() {
        if (cleanup != null) {
            cleanup.delete(List.of(PREFIX + "messages", PREFIX + "consumed"));
        }
    }

    @Test
    void theEndpointServesAMasterWithReplicas() {
        Map<?, ?> info = http.getForObject("/api/redis", Map.class);
        assertThat(info.get("role")).isEqualTo("master");
        assertThat((Integer) info.get("connectedReplicas")).isGreaterThanOrEqualTo(1);
    }

    @Test
    void aMessagePublishedOverHttpIsConsumedAndDisplayed() {
        var response = http.postForEntity("/api/messages", Map.of("sender", "it", "text", "héllo ✓"), Message.class);
        assertThat(response.getStatusCode()).isEqualTo(HttpStatus.CREATED);
        Message sent = response.getBody();

        await().atMost(WAIT).untilAsserted(() ->
                assertThat(List.of(http.getForObject("/api/messages/consumed?limit=1000", ConsumedMessage[].class)))
                        .extracting(ConsumedMessage::message).contains(sent));
        assertThat(List.of(http.getForObject("/api/messages?limit=1000", Message[].class))).contains(sent);
    }

    @Test
    void everyMessageIsConsumedExactlyOnce() {
        Set<String> sent = new HashSet<>();
        for (int i = 0; i < 200; i++) {
            sent.add(messages.publish("batch", "n" + i).id());
        }
        await().atMost(WAIT).untilAsserted(() ->
                assertThat(messages.consumed(10_000).stream().map(c -> c.message().id()).filter(sent::contains).toList())
                        .containsExactlyInAnyOrderElementsOf(sent));
    }

    @Test
    void messagesAreBroadcastLive() {
        // Subscribing is asynchronous, so publish until one arrives
        await().atMost(WAIT).pollInterval(Duration.ofMillis(300)).until(() -> {
            String id = messages.publish("live", "ping").id();
            Thread.sleep(200);
            return live.recent().stream().anyMatch(m -> m.contains(id));
        });
    }

    @Test
    void messagesAbandonedByADeadConsumerAreTakenOver() {
        consumer.stop();
        String id = messages.publish("abandoned", "x").id();
        List<String> read = redis.<Object, Object>opsForStream().read(Consumer.from(props.group(), "dead"),
                        StreamReadOptions.empty().count(100), StreamOffset.create(props.stream(), ReadOffset.lastConsumed()))
                .stream().map(r -> String.valueOf(r.getValue().get("id"))).toList();
        assertThat(read).contains(id);      // read, but never acknowledged
        consumer.start();
        await().atMost(WAIT).untilAsserted(() ->
                assertThat(messages.consumed(10_000)).extracting(c -> c.message().id()).contains(id));
    }

    @Test
    void theAppUserCannotRunDangerousCommands() {
        assertThatThrownBy(() -> redis.execute((RedisCallback<Object>) c -> {
            c.serverCommands().flushAll();
            return null;
        })).hasStackTraceContaining("NOPERM");
    }
}
