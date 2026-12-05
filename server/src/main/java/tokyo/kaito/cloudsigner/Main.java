// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

package tokyo.kaito.cloudsigner;

import com.google.cloud.storage.StorageOptions;
import com.google.gson.Gson;
import com.google.gson.GsonBuilder;
import com.sun.net.httpserver.HttpExchange;
import com.sun.net.httpserver.HttpServer;
import java.io.IOException;
import java.net.InetSocketAddress;
import java.nio.charset.StandardCharsets;
import java.nio.file.NoSuchFileException;
import java.nio.file.Path;
import java.time.Duration;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.concurrent.Executors;

/**
 * Cloud Run entry point: {@code POST /sign} and {@code GET /healthz}.
 *
 * <p>Cloud Run IAM has already authenticated the caller. Anything unexpected fails the request
 * at once; the caller's workflow can simply run again.
 */
public final class Main {

    static final int MAX_BODY_BYTES = 1 << 20;
    static final Duration COMMAND_TIMEOUT = Duration.ofMinutes(10);

    private static final Gson GSON = new GsonBuilder().disableHtmlEscaping().create();

    private Main() {}

    public static void main(String[] args) throws Exception {
        Path home = Path.of(env("CODE_SIGN_TOOL_PATH"));
        String bucket = env("BUCKET");
        boolean malwareScan = Boolean.parseBoolean(System.getenv().getOrDefault("MALWARE_SCAN", "true"));
        var tool = new CodeSignTool(CodeSignTool.javaCommand("java", home), home,
                env("ESIGNER_USERNAME"), env("ESIGNER_PASSWORD"), env("ESIGNER_CREDENTIAL_ID"),
                env("ESIGNER_TOTP_SECRET"), COMMAND_TIMEOUT);
        var signer = new Signer(StorageOptions.getDefaultInstance().getService(), bucket, tool, malwareScan);

        int port = Integer.parseInt(System.getenv().getOrDefault("PORT", "8080"));
        HttpServer server = HttpServer.create(new InetSocketAddress(port), 0);
        server.setExecutor(Executors.newVirtualThreadPerTaskExecutor());
        server.createContext("/sign", exchange -> {
            try (exchange) {
                handleSign(exchange, signer);
            }
        });
        server.createContext("/healthz", exchange -> {
            try (exchange) {
                exchange.sendResponseHeaders(204, -1);
            }
        });

        // Cloud Run sends SIGTERM and allows 10 seconds before SIGKILL.
        Runtime.getRuntime().addShutdownHook(new Thread(() -> {
            log("INFO", "shutting down", Map.of());
            server.stop(8);
        }));

        server.start();
        log("INFO", "listening", Map.of("bucket", bucket, "malware_scan", malwareScan));
    }

    private static void handleSign(HttpExchange exchange, Signer signer) throws IOException {
        if (!exchange.getRequestMethod().equals("POST")) {
            exchange.getResponseHeaders().set("Allow", "POST");
            respond(exchange, 405, Map.of("error", "use POST"));
            return;
        }

        var context = new LinkedHashMap<String, Object>();
        context.put("github_repository", exchange.getRequestHeaders().getFirst("X-GitHub-Repository"));
        context.put("github_run", exchange.getRequestHeaders().getFirst("X-GitHub-Run"));

        SignRequest request;
        try {
            byte[] body = exchange.getRequestBody().readNBytes(MAX_BODY_BYTES + 1);
            if (body.length > MAX_BODY_BYTES) {
                throw new IllegalArgumentException("request body is larger than " + MAX_BODY_BYTES + " bytes");
            }
            request = SignRequest.parse(new String(body, StandardCharsets.UTF_8));
        } catch (IllegalArgumentException e) {
            log("WARNING", "bad request", with(context, "error", e.getMessage()));
            respond(exchange, 400, Map.of("error", e.getMessage()));
            return;
        }
        context.put("request_id", request.requestId());
        context.put("files", request.files());
        log("INFO", "sign request", context);

        try {
            var signed = signer.sign(request);
            log("INFO", "signed", context);
            respond(exchange, 200, Map.of("request_id", request.requestId(), "signed", signed));
        } catch (NoSuchFileException e) {
            log("WARNING", "input not found", with(context, "error", e.getMessage()));
            respond(exchange, 404, Map.of("error", "input not found: " + e.getMessage()));
        } catch (CodeSignTool.SigningException e) {
            log("ERROR", "signing failed", with(with(context, "error", e.getMessage()), "output", e.output()));
            respond(exchange, 422, Map.of("error", e.getMessage(), "output", e.output()));
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            respond(exchange, 503, Map.of("error", "server is shutting down"));
        } catch (Exception e) {
            log("ERROR", "internal error", with(context, "error", e.toString()));
            respond(exchange, 500, Map.of("error", "internal error"));
        }
    }

    private static String env(String name) {
        String value = System.getenv(name);
        if (value == null || value.isEmpty()) {
            throw new IllegalStateException("missing required environment variable " + name);
        }
        return value;
    }

    private static Map<String, Object> with(Map<String, Object> fields, String name, Object value) {
        var result = new LinkedHashMap<>(fields);
        result.put(name, value);
        return result;
    }

    /** One JSON object per line, with the field names Cloud Logging reads. */
    private static void log(String severity, String message, Map<String, Object> fields) {
        var entry = new LinkedHashMap<String, Object>();
        entry.put("severity", severity);
        entry.put("message", message);
        entry.putAll(fields);
        String line = GSON.toJson(entry);
        synchronized (System.out) {
            System.out.println(line);
        }
    }

    private static void respond(HttpExchange exchange, int status, Object body) throws IOException {
        byte[] bytes = GSON.toJson(body).getBytes(StandardCharsets.UTF_8);
        exchange.getResponseHeaders().set("Content-Type", "application/json");
        exchange.sendResponseHeaders(status, bytes.length);
        exchange.getResponseBody().write(bytes);
    }
}
