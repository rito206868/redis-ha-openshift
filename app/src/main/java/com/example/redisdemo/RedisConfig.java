package com.example.redisdemo;

import io.lettuce.core.ClientOptions;
import io.lettuce.core.resource.Delay;
import java.time.Duration;
import org.springframework.boot.autoconfigure.data.redis.ClientResourcesBuilderCustomizer;
import org.springframework.boot.autoconfigure.data.redis.LettuceClientOptionsBuilderCustomizer;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.data.redis.connection.RedisConnectionFactory;
import org.springframework.data.redis.listener.ChannelTopic;
import org.springframework.data.redis.listener.RedisMessageListenerContainer;

@Configuration
class RedisConfig {

    /** Lettuce backs off up to 30s by default, which would outlast the failover itself. */
    @Bean
    ClientResourcesBuilderCustomizer fastReconnect() {
        return builder -> builder.reconnectDelay(Delay.constant(Duration.ofMillis(500)));
    }

    /** While disconnected, fail at once instead of queueing writes that the caller believes have failed. */
    @Bean
    LettuceClientOptionsBuilderCustomizer rejectWhileDisconnected() {
        return builder -> builder.disconnectedBehavior(ClientOptions.DisconnectedBehavior.REJECT_COMMANDS);
    }

    @Bean
    RedisMessageListenerContainer liveListener(RedisConnectionFactory factory, LiveFeed feed, DemoProperties props) {
        var container = new RedisMessageListenerContainer() {
            @Override
            public boolean isAutoStartup() {
                return false;   // see LiveFeedStarter
            }
        };
        container.setConnectionFactory(factory);
        container.setRecoveryInterval(1000);
        container.addMessageListener(feed, new ChannelTopic(props.liveChannel()));
        return container;
    }
}
