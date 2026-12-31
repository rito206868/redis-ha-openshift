package com.example.redisdemo;

import jakarta.validation.Valid;
import jakarta.validation.constraints.Max;
import jakarta.validation.constraints.Min;
import jakarta.validation.constraints.NotBlank;
import jakarta.validation.constraints.Size;
import java.util.List;
import java.util.Map;
import org.springframework.core.NestedExceptionUtils;
import org.springframework.dao.DataAccessException;
import org.springframework.http.HttpStatus;
import org.springframework.http.MediaType;
import org.springframework.http.ProblemDetail;
import org.springframework.web.bind.annotation.ExceptionHandler;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RequestParam;
import org.springframework.web.bind.annotation.ResponseStatus;
import org.springframework.web.bind.annotation.RestController;
import org.springframework.web.servlet.mvc.method.annotation.SseEmitter;

@RestController
@RequestMapping("/api")
class MessageController {

    record PublishRequest(@NotBlank @Size(max = 100) String sender, @NotBlank @Size(max = 10_000) String text) {
    }

    private final MessageService messages;
    private final LiveFeed live;

    MessageController(MessageService messages, LiveFeed live) {
        this.messages = messages;
        this.live = live;
    }

    @PostMapping("/messages")
    @ResponseStatus(HttpStatus.CREATED)
    Message publish(@Valid @RequestBody PublishRequest request) {
        return messages.publish(request.sender(), request.text());
    }

    @GetMapping("/messages")
    List<Message> published(@RequestParam(defaultValue = "50") @Min(1) @Max(10_000) int limit) {
        return messages.published(limit);
    }

    @GetMapping("/messages/consumed")
    List<ConsumedMessage> consumed(@RequestParam(defaultValue = "50") @Min(1) @Max(10_000) int limit) {
        return messages.consumed(limit);
    }

    @GetMapping(path = "/messages/live", produces = MediaType.TEXT_EVENT_STREAM_VALUE)
    SseEmitter live() {
        return live.subscribe();
    }

    @GetMapping("/redis")
    Map<String, Object> redis() {
        return messages.serverInfo();
    }

    /** Expected for a few seconds during a failover; the caller should retry. */
    @ExceptionHandler(DataAccessException.class)
    ProblemDetail redisUnavailable(DataAccessException e) {
        return ProblemDetail.forStatusAndDetail(HttpStatus.SERVICE_UNAVAILABLE,
                "Redis unavailable: " + NestedExceptionUtils.getMostSpecificCause(e).getMessage());
    }
}
