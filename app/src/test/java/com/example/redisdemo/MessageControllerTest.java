package com.example.redisdemo;

import static org.mockito.ArgumentMatchers.any;
import static org.mockito.Mockito.verifyNoInteractions;
import static org.mockito.Mockito.when;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.jsonPath;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

import java.util.List;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.autoconfigure.web.servlet.WebMvcTest;
import org.springframework.data.redis.RedisConnectionFailureException;
import org.springframework.http.MediaType;
import org.springframework.test.context.bean.override.mockito.MockitoBean;
import org.springframework.test.web.servlet.MockMvc;

/** Unit tests: no Redis needed. */
@WebMvcTest(MessageController.class)
class MessageControllerTest {

    private static final Message MESSAGE = new Message("m1", "1-0", "alice", "hi", "2026-01-01T00:00:00Z");

    @Autowired MockMvc mvc;
    @MockitoBean MessageService messages;
    @MockitoBean LiveFeed live;

    @Test
    void publishReturnsTheStoredMessage() throws Exception {
        when(messages.publish("alice", "hi")).thenReturn(MESSAGE);
        mvc.perform(post("/api/messages").contentType(MediaType.APPLICATION_JSON)
                        .content("{\"sender\":\"alice\",\"text\":\"hi\"}"))
                .andExpect(status().isCreated())
                .andExpect(jsonPath("$.id").value("m1"))
                .andExpect(jsonPath("$.streamId").value("1-0"));
    }

    @Test
    void blankTextIsRejectedBeforeReachingRedis() throws Exception {
        mvc.perform(post("/api/messages").contentType(MediaType.APPLICATION_JSON)
                        .content("{\"sender\":\"alice\",\"text\":\" \"}"))
                .andExpect(status().isBadRequest());
        verifyNoInteractions(messages);
    }

    @Test
    void outOfRangeLimitIsRejected() throws Exception {
        mvc.perform(get("/api/messages?limit=0")).andExpect(status().isBadRequest());
        verifyNoInteractions(messages);
    }

    @Test
    void consumedMessagesAreListed() throws Exception {
        when(messages.consumed(5)).thenReturn(List.of(new ConsumedMessage(MESSAGE, "pod-1", "2026-01-01T00:00:01Z")));
        mvc.perform(get("/api/messages/consumed?limit=5"))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$[0].message.text").value("hi"))
                .andExpect(jsonPath("$[0].consumedBy").value("pod-1"));
    }

    @Test
    void redisOutageBecomes503() throws Exception {
        when(messages.publish(any(), any())).thenThrow(new RedisConnectionFailureException("down"));
        mvc.perform(post("/api/messages").contentType(MediaType.APPLICATION_JSON)
                        .content("{\"sender\":\"alice\",\"text\":\"hi\"}"))
                .andExpect(status().isServiceUnavailable())
                .andExpect(jsonPath("$.detail").value("Redis unavailable: down"));
    }
}
