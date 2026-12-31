package com.example.redisdemo;

import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.util.Deque;
import java.util.List;
import java.util.concurrent.ConcurrentLinkedDeque;
import java.util.concurrent.CopyOnWriteArrayList;
import org.springframework.data.redis.connection.MessageListener;
import org.springframework.http.MediaType;
import org.springframework.stereotype.Component;
import org.springframework.web.servlet.mvc.method.annotation.SseEmitter;

/** Receives the Pub/Sub channel and forwards it to connected browsers. */
@Component
class LiveFeed implements MessageListener {

    private static final int KEEP = 100;

    private final List<SseEmitter> clients = new CopyOnWriteArrayList<>();
    private final Deque<String> recent = new ConcurrentLinkedDeque<>();

    @Override
    public void onMessage(org.springframework.data.redis.connection.Message message, byte[] pattern) {
        String body = new String(message.getBody(), StandardCharsets.UTF_8);
        recent.addFirst(body);
        while (recent.size() > KEEP) {
            recent.pollLast();
        }
        for (SseEmitter client : clients) {
            try {
                client.send(SseEmitter.event().name("message").data(body, MediaType.APPLICATION_JSON));
            } catch (IOException | IllegalStateException e) {
                clients.remove(client);
            }
        }
    }

    SseEmitter subscribe() {
        SseEmitter client = new SseEmitter(0L);
        client.onCompletion(() -> clients.remove(client));
        client.onError(e -> clients.remove(client));
        clients.add(client);
        return client;
    }

    List<String> recent() {
        return List.copyOf(recent);
    }
}
