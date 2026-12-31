package com.example.redisdemo;

import com.fasterxml.jackson.core.JsonProcessingException;
import com.fasterxml.jackson.databind.ObjectMapper;
import java.time.Instant;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Properties;
import java.util.UUID;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.dao.DataAccessException;
import org.springframework.data.domain.Range;
import org.springframework.data.redis.connection.Limit;
import org.springframework.data.redis.connection.RedisStreamCommands.XAddOptions;
import org.springframework.data.redis.connection.stream.RecordId;
import org.springframework.data.redis.connection.stream.StreamRecords;
import org.springframework.data.redis.core.RedisCallback;
import org.springframework.data.redis.core.RedisOperations;
import org.springframework.data.redis.core.SessionCallback;
import org.springframework.data.redis.core.StringRedisTemplate;
import org.springframework.stereotype.Service;

@Service
public class MessageService {

    private static final Logger log = LoggerFactory.getLogger(MessageService.class);

    private final StringRedisTemplate redis;
    private final ObjectMapper json;
    private final DemoProperties props;

    MessageService(StringRedisTemplate redis, ObjectMapper json, DemoProperties props) {
        this.redis = redis;
        this.json = json;
        this.props = props;
    }

    /** Appends to the stream (stored, consumed once) and broadcasts on Pub/Sub (seen live by every pod). */
    public Message publish(String sender, String text) {
        Map<String, String> fields = new LinkedHashMap<>();
        fields.put("id", UUID.randomUUID().toString());
        fields.put("sender", sender);
        fields.put("text", text);
        fields.put("publishedAt", Instant.now().toString());

        RecordId recordId = redis.opsForStream().add(
                StreamRecords.newRecord().in(props.stream()).ofMap(fields),
                XAddOptions.maxlen(props.maxEntries()).approximateTrimming(true));
        Message message = new Message(fields.get("id"), String.valueOf(recordId), sender, text, fields.get("publishedAt"));

        try {
            redis.convertAndSend(props.liveChannel(), write(message));
        } catch (DataAccessException e) {
            log.warn("Message {} is stored but was not broadcast: {}", message.id(), e.getMessage());
        }
        return message;
    }

    /** Newest first. */
    public List<Message> published(int limit) {
        return redis.<Object, Object>opsForStream()
                .reverseRange(props.stream(), Range.unbounded(), Limit.limit().count(limit)).stream()
                .map(r -> Message.from(r.getId().getValue(), r.getValue()))
                .toList();
    }

    /** Newest first. */
    public List<ConsumedMessage> consumed(int limit) {
        List<String> rows = redis.opsForList().range(props.consumedKey(), 0, limit - 1L);
        return rows == null ? List.of() : rows.stream().map(this::readConsumed).toList();
    }

    /** Records the message as consumed and acknowledges it in one transaction. */
    void complete(Message message) {
        String row = write(new ConsumedMessage(message, props.consumerName(), Instant.now().toString()));
        redis.execute(new SessionCallback<List<Object>>() {
            @Override
            @SuppressWarnings("unchecked")
            public <K, V> List<Object> execute(RedisOperations<K, V> ops) {
                var tx = (RedisOperations<String, String>) ops;
                tx.multi();
                tx.opsForList().leftPush(props.consumedKey(), row);
                tx.opsForList().trim(props.consumedKey(), 0, props.maxEntries() - 1L);
                tx.opsForStream().acknowledge(props.stream(), props.group(), message.streamId());
                return tx.exec();
            }
        });
    }

    /** What the server behind the proxy says about itself. */
    public Map<String, Object> serverInfo() {
        Properties replication = info("replication");
        Properties server = info("server");
        Map<String, Object> result = new LinkedHashMap<>();
        result.put("role", replication.getProperty("role"));
        result.put("connectedReplicas", Integer.parseInt(replication.getProperty("connected_slaves", "0")));
        result.put("redisVersion", server.getProperty("redis_version"));
        result.put("runId", server.getProperty("run_id"));
        result.put("servedBy", props.consumerName());
        return result;
    }

    private Properties info(String section) {
        return redis.execute((RedisCallback<Properties>) c -> c.serverCommands().info(section));
    }

    private String write(Object value) {
        try {
            return json.writeValueAsString(value);
        } catch (JsonProcessingException e) {
            throw new IllegalStateException(e);
        }
    }

    private ConsumedMessage readConsumed(String row) {
        try {
            return json.readValue(row, ConsumedMessage.class);
        } catch (JsonProcessingException e) {
            throw new IllegalStateException(e);
        }
    }
}
