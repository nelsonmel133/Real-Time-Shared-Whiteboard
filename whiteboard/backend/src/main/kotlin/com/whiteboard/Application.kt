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
import org.slf4j.LoggerFactory
import java.time.Duration
import java.util.concurrent.CopyOnWriteArraySet

// -----------------------------------------------------------------------------
// LOGGING
// -----------------------------------------------------------------------------
// A dedicated SLF4J logger. Ktor pulls in Logback (see logback.xml) as the
// concrete implementation. Using a real logger (vs. println) gives us log
// levels (info/warn/error), timestamps, and thread names for free — all of
// which matter the moment you have more than one client connected and need
// to untangle what happened in what order.
private val logger = LoggerFactory.getLogger("WhiteboardServer")

// -----------------------------------------------------------------------------
// DATA MODEL
// -----------------------------------------------------------------------------

@Serializable
data class DrawPoint(
    val x: Float,
    val y: Float,
    // "action" mirrors a Dart enum sent as a string: "down" | "move" | "up"
    val action: String,
    // nullable Int? — Kotlin's null-safety forces us to be explicit that this
    // field CAN be absent/null. Each client gets an id so we can assign colors.
    val clientId: Int? = null
) {
    // A validation helper. Kotlin lets you attach plain functions directly to
    // a data class body. We keep this cheap and synchronous — no I/O.
    fun isValid(): Boolean {
        val actionValid = action == "down" || action == "move" || action == "up"
        // Reject NaN/Infinite floats — a malformed or malicious client could
        // send these and corrupt every other client's canvas rendering.
        val coordsValid = x.isFinite() && y.isFinite()
        return actionValid && coordsValid
    }
}

fun main() {
    embeddedServer(Netty, port = 8080, host = "0.0.0.0", module = Application::module)
        .start(wait = true) // wait = true blocks the main thread, keeping the server alive
}

// A CopyOnWriteArraySet is a thread-safe Set implementation. Because many
// coroutines (one per connected WebSocket client) can add/remove/iterate
// concurrently, we need a collection that's safe under concurrent mutation.
private val activeSessions = CopyOnWriteArraySet<ClientSession>()
private val sessionMutex = Mutex() // protects clientId counter increments
private var nextClientId = 0

data class ClientSession(val id: Int, val session: DefaultWebSocketServerSession)

fun Application.module() {
    install(WebSockets) {
        pingPeriod = Duration.ofSeconds(15) // keep-alive pings prevent proxies/NATs from closing idle sockets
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
        anyHost() // local-dev only: fine because nothing here is deployed publicly
        allowHeader(io.ktor.http.HttpHeaders.ContentType)
    }

    install(StatusPages) {
        exception<Throwable> { call, cause ->
            logger.error("Unhandled exception on ${call.request.uri}", cause)
            call.respondText(
                "Server error: ${cause.message}",
                status = io.ktor.http.HttpStatusCode.InternalServerError
            )
        }
    }

    val json = Json { ignoreUnknownKeys = true }

    routing {
        get("/") {
            call.respondText("Whiteboard backend is running. Connect to ws://<host>:8080/draw")
        }

        // A lightweight liveness endpoint, separate from "/", so tooling
        // (or you, manually) can check server health without depending on
        // the human-readable message above ever staying the same.
        get("/health") {
            call.respondText("OK")
        }

        webSocket("/draw") {
            val myId = sessionMutex.withLock { nextClientId++ }
            val mySession = ClientSession(myId, this)
            activeSessions.add(mySession)

            logger.info("Client $myId connected. Total sessions: ${activeSessions.size}")

            try {
                incoming.consumeEach { frame ->
                    when (frame) {
                        is Frame.Text -> {
                            val rawJson = frame.readText()

                            val point = runCatching {
                                json.decodeFromString<DrawPoint>(rawJson)
                            }.getOrNull()

                            // Reject anything that failed to parse OR failed
                            // our semantic validation (bad action string,
                            // non-finite coordinates). We log at WARN rather
                            // than ERROR since a single bad frame from a
                            // client isn't a server fault.
                            if (point == null || !point.isValid()) {
                                logger.warn("Client $myId sent invalid payload: $rawJson")
                                return@consumeEach
                            }

                            val stamped = point.copy(clientId = myId)
                            val outgoing = json.encodeToString(stamped)

                            for (client in activeSessions) {
                                if (client.id != myId) {
                                    runCatching {
                                        client.session.send(Frame.Text(outgoing))
                                    }.onFailure { err ->
                                        // A send failure to one peer (e.g. it just
                                        // disconnected) shouldn't stop broadcasting
                                        // to everyone else in the loop.
                                        logger.warn("Failed to deliver to client ${client.id}: ${err.message}")
                                    }
                                }
                            }
                        }
                        // Explicitly acknowledging a client-initiated close lets
                        // us log a clean disconnect distinctly from a network
                        // error — useful when debugging flaky connections.
                        is Frame.Close -> {
                            logger.info("Client $myId sent a close frame.")
                        }
                        else -> {
                            // Ping/Pong/Binary frames are handled automatically
                            // by the WebSockets plugin; nothing to do here.
                        }
                    }
                }
            } catch (e: Exception) {
                logger.warn("Client $myId connection ended with error: ${e.localizedMessage}")
            } finally {
                // finally ALWAYS runs, whether the loop ended normally,
                // via exception, or via client disconnect — critical for cleanup.
                activeSessions.remove(mySession)
                logger.info("Client $myId disconnected. Total sessions: ${activeSessions.size}")
            }
        }
    }
}
