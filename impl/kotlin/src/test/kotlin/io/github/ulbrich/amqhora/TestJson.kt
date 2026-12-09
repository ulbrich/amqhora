package io.github.ulbrich.amqhora

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.boolean
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import java.nio.file.Files
import java.nio.file.Paths

// Reading the conformance files: one set of accessors for every test.

/** A file of `conformance/`, parsed. */
fun conformanceJson(name: String): JsonElement =
    Json.parseToJsonElement(Files.readString(Paths.get("../../conformance").resolve(name)))

/** The text of member [key]; fails without it. */
fun JsonElement.str(key: String): String = jsonObject.getValue(key).jsonPrimitive.content

/** The text of member [key]; `null` if it is missing or `null`. */
fun JsonElement.strOrNull(key: String): String? =
    (jsonObject[key] as? JsonPrimitive)?.takeIf { it !is JsonNull }?.content

/** The bytes of member [key], written as hex. */
fun JsonElement.bytes(key: String): ByteArray = unhex(str(key))

fun JsonElement.int(key: String): Int = jsonObject.getValue(key).jsonPrimitive.int

/** The ID of member [key]. */
fun JsonElement.id(key: String): Id = Id.parse(str(key))

/** The boolean of member [key]; `false` if it is missing. */
fun JsonElement.flag(key: String): Boolean = (jsonObject[key] as? JsonPrimitive)?.boolean ?: false

/** The object of member [key]. */
fun JsonElement.obj(key: String): JsonObject = jsonObject.getValue(key).jsonObject
