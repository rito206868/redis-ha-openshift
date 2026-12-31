package com.example.redisdemo;

import java.time.Duration;
import org.springframework.boot.context.properties.ConfigurationProperties;

@ConfigurationProperties("demo")
public record DemoProperties(String stream, String group, String consumedKey, String liveChannel, int maxEntries,
                             Duration pollBlock, Duration claimIdle, String consumerName) {
}
