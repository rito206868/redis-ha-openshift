package com.example.redisdemo;

import java.util.Map;

/** A published message. {@code id} is ours; {@code streamId} is assigned by Redis. */
public record Message(String id, String streamId, String sender, String text, String publishedAt) {

    static Message from(String streamId, Map<Object, Object> f) {
        return new Message(str(f, "id"), streamId, str(f, "sender"), str(f, "text"), str(f, "publishedAt"));
    }

    private static String str(Map<Object, Object> fields, String key) {
        Object value = fields.get(key);
        return value == null ? "" : value.toString();
    }
}
