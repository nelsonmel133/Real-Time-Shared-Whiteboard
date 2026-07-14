package com.whiteboard

import io.ktor.serialization.kotlinx.json.*
import io.ktor.server.application.*
import io.ktor.server.engine.*
import io.ktor.server.netty.*
import io.ktor.server.plugins.contentnegotiation.*
import io.ktor.server.plugins.cors.routing.*
import io.ktor.server.plugins.statuspages.*
import io.ktor.server.response.*
import io.ktor.server.routing.*
import io.ktor.server.websocket.*
import io.ktor.websocket.*
import kotlinx.coroutines.channels.consumeEach
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import java.time.Duration
import java.util.concurrent.CopyOnWriteArraySet

// -----------------------------------------------------------------------------
// DATA MODEL
// -----------------------------------------------------------------------------

// @Serializable is a Kotlin annotation (from kotlinx.serialization) that generates
// a compile-time serializer for this class — no runtime reflection needed.
// Kotlin data classes auto-generate equals(), hashCode(), toString(), and copy().
@Serializable
data class DrawPoint(
    val x: Float,
    val y: Float,
    // "action" mirrors a Dart enum sent as a string: "down" | "move" | "up"
    val action: String,
    // nullable Int? — Kotlin's null-safety forces us to be explicit that this
    // field CAN be absent/null. Each client gets an id so we can assign colors.
    val clientId: Int? = null
)

// The entry point. Ktor's "EngineMain" reads application.conf / env vars for
// host/port, but here we hardcode it via embeddedServer for a self-contained demo.
fun main() {
    embeddedServer(Netty, port = 8080, host = "0.0.0.0", module = Application::module)
        .start(wait = true) // wait = true blocks the main thread, keeping the server alive
}

// A CopyOnWriteArraySet is a thread-safe Set implementation. Because many
// coroutines (one per connected WebSocket client) can add/remove/iterate
// concurrently, we need a collection that's safe under concurrent mutation.
// (An alternative would be a regular MutableSet guarded by a Mutex — we use
// both approaches below for illustration.)
private val activeSessions = CopyOnWriteArraySet<ClientSession>()
private val sessionMutex = Mutex() // protects clientId counter increments
private var nextClientId = 0

// Small wrapper class pairing a WebSocketSession with a unique id, so we can
// tell clients apart (e.g., for assigning a draw color per user).
data class ClientSession(val id: Int, val session: DefaultWebSocketServerSession)

fun Application.module() {
    // ---------------------------------------------------------------
    // PLUGIN INSTALLATION — Ktor uses a DSL (Domain Specific Language)
    // where install(Plugin) { config } wires middleware into the pipeline.
    // ---------------------------------------------------------------

    install(WebSockets) {
        pingPeriod = Duration.ofSeconds(15) // keep-alive pings prevent proxies from closing idle sockets
        timeout = Duration.ofSeconds(15)
        maxFrameSize = Long.MAX_VALUE
        masking = false
    }

    install(ContentNegotiation) {
        json(Json {
            prettyPrint = true
            isLenient = true
            ignoreUnknownKeys = true // don't crash if Dart sends extra fields later
        })
    }

    install(CORS) {
        anyHost() // demo-only: in production, restrict to your Flutter web domain
        allowHeader(io.ktor.http.HttpHeaders.ContentType)
    }

    install(StatusPages) {
        exception<Throwable> { call, cause ->
            call.respondText("Server error: ${cause.message}", status = io.ktor.http.HttpStatusCode.InternalServerError)
        }
    }

    val json = Json { ignoreUnknownKeys = true }

    routing {
        get("/") {
            call.respondText("Whiteboard backend is running. Connect to ws://<host>:8080/draw")
        }

        // ---------------------------------------------------------------
        // WEBSOCKET ROUTE: /draw
        // ---------------------------------------------------------------
        // `webSocket` is a Ktor extension function providing a coroutine-based
        // DSL. Inside the block, `this` is a DefaultWebSocketServerSession —
        // a suspending, bidirectional message stream.
        webSocket("/draw") {
            // Assign a unique id to this connection under a Mutex lock to avoid
            // two coroutines racing on `nextClientId++` simultaneously.
            val myId = sessionMutex.withLock { nextClientId++ }
            val mySession = ClientSession(myId, this)
            activeSessions.add(mySession)

            println("Client $myId connected. Total sessions: ${activeSessions.size}")

            try {
                // `incoming` is a ReceiveChannel<Frame>. consumeEach is a suspend
                // function that loops until the channel closes (client disconnects)
                // or an exception is thrown — it's Kotlin's coroutine equivalent
                // of a Dart `await for (var frame in incoming)` loop.
                incoming.consumeEach { frame ->
                    // Frame is a sealed class: Text, Binary, Close, Ping, Pong.
                    // `is` performs a smart cast — inside this branch, `frame`
                    // is automatically treated as Frame.Text (no manual casting).
                    if (frame is Frame.Text) {
                        val rawJson = frame.readText()

                        // Deserialize the incoming JSON into our typed data class.
                        // runCatching wraps this in a Result so a malformed
                        // payload from one client can't crash the whole server.
                        val point = runCatching {
                            json.decodeFromString<DrawPoint>(rawJson)
                        }.getOrNull() ?: return@consumeEach // skip malformed frames

                        // Stamp the point with the sender's id, then broadcast
                        // to every OTHER connected client.
                        val stamped = point.copy(clientId = myId) // copy() = data class immutable update
                        val outgoing = json.encodeToString(stamped)

                        // Iterate a thread-safe snapshot of sessions and push
                        // the update to everyone except the sender.
                        for (client in activeSessions) {
                            if (client.id != myId) {
                                // send() is a suspend function — Ktor's WebSocket
                                // send calls must be sequential per-session, which
                                // is naturally guaranteed here since we're on one
                                // coroutine driving this loop.
                                runCatching {
                                    client.session.send(Frame.Text(outgoing))
                                }
                            }
                        }
                    }
                }
            } catch (e: Exception) {
                println("Client $myId error: ${e.localizedMessage}")
            } finally {
                // finally ALWAYS runs, whether the loop ended normally,
                // via exception, or via client disconnect — critical for cleanup.
                activeSessions.remove(mySession)
                println("Client $myId disconnected. Total sessions: ${activeSessions.size}")
            }
        }
    }
}
