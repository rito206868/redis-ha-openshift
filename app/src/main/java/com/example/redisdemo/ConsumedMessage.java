package com.example.redisdemo;

public record ConsumedMessage(Message message, String consumedBy, String consumedAt) {
}
