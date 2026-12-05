// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

package tokyo.kaito.cloudsigner;

import com.google.gson.FieldNamingPolicy;
import com.google.gson.Gson;
import com.google.gson.GsonBuilder;
import com.google.gson.JsonParseException;
import com.google.gson.JsonParser;
import java.util.HashSet;
import java.util.List;
import java.util.Set;
import java.util.regex.Pattern;

/**
 * Body of {@code POST /sign}.
 *
 * @param requestId   names the folders in/{requestId}/ and out/{requestId}/ of the transfer bucket
 * @param files       paths relative to in/{requestId}/
 * @param programName optional program name shown when an MSI installer is run
 */
record SignRequest(String requestId, List<String> files, String programName) {

    static final int MAX_FILES = 100;

    private static final Pattern REQUEST_ID = Pattern.compile("[A-Za-z0-9][A-Za-z0-9._-]{0,127}");
    private static final Set<String> FIELDS = Set.of("request_id", "files", "program_name");
    private static final Gson GSON = new GsonBuilder()
            .setFieldNamingPolicy(FieldNamingPolicy.LOWER_CASE_WITH_UNDERSCORES)
            .create();

    /** Parses and validates a request; throws {@link IllegalArgumentException} on any problem. */
    static SignRequest parse(String json) {
        SignRequest request;
        try {
            var element = JsonParser.parseString(json);
            if (!element.isJsonObject()) {
                throw new IllegalArgumentException("request body must be a JSON object");
            }
            for (String key : element.getAsJsonObject().keySet()) {
                if (!FIELDS.contains(key)) {
                    throw new IllegalArgumentException("unknown field " + key);
                }
            }
            request = GSON.fromJson(element, SignRequest.class);
        } catch (JsonParseException | IllegalStateException e) {
            throw new IllegalArgumentException("invalid JSON: " + e.getMessage());
        }
        request.validate();
        return request;
    }

    void validate() {
        if (requestId == null || !REQUEST_ID.matcher(requestId).matches()) {
            throw new IllegalArgumentException("request_id must match " + REQUEST_ID.pattern());
        }
        if (files == null || files.isEmpty() || files.size() > MAX_FILES) {
            throw new IllegalArgumentException("files must contain 1 to " + MAX_FILES + " entries");
        }
        // batch_sign reads one flat folder, so every file needs its own base name.
        Set<String> baseNames = new HashSet<>();
        for (String file : files) {
            validateFile(file);
            if (!baseNames.add(baseName(file))) {
                throw new IllegalArgumentException("more than one file is named " + baseName(file));
            }
        }
        if (programName != null && (programName.length() > 200 || hasControlCharacter(programName))) {
            throw new IllegalArgumentException("program_name must be at most 200 printable characters");
        }
    }

    /** Accepts a canonical, relative, slash-separated path that stays inside the request folder. */
    private static void validateFile(String name) {
        if (name == null || name.isEmpty() || name.length() > 512
                || name.startsWith("/") || name.indexOf('\\') >= 0 || hasControlCharacter(name)) {
            throw new IllegalArgumentException("invalid file name " + name);
        }
        for (String segment : name.split("/", -1)) {
            if (segment.isEmpty() || segment.equals(".") || segment.equals("..")) {
                throw new IllegalArgumentException("invalid file name " + name);
            }
        }
    }

    static String baseName(String file) {
        return file.substring(file.lastIndexOf('/') + 1);
    }

    private static boolean hasControlCharacter(String s) {
        return s.chars().anyMatch(Character::isISOControl);
    }
}
