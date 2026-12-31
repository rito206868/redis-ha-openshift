package com.example.redisdemo;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.boot.context.event.ApplicationReadyEvent;
import org.springframework.context.event.EventListener;
import org.springframework.data.redis.listener.RedisMessageListenerContainer;
import org.springframework.stereotype.Component;

/**
 * Subscribes in the background. The container recovers by itself once connected, but its first connection
 * must succeed; started by Spring, it would stop the application from booting while Redis is down.
 */
@Component
class LiveFeedStarter {

    private static final Logger log = LoggerFactory.getLogger(LiveFeedStarter.class);

    private final RedisMessageListenerContainer container;

    LiveFeedStarter(RedisMessageListenerContainer container) {
        this.container = container;
    }

    @EventListener(ApplicationReadyEvent.class)
    void start() {
        Thread.ofPlatform().daemon().name("live-feed-starter").start(() -> {
            while (true) {
                try {
                    container.start();
                    return;
                } catch (RuntimeException e) {
                    log.warn("Cannot subscribe to the live feed yet, retrying: {}", e.getMessage());
                    container.stop();
                }
                try {
                    Thread.sleep(1000);
                } catch (InterruptedException e) {
                    return;
                }
            }
        });
    }
}
