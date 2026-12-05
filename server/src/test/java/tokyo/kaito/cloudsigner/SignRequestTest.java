// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

package tokyo.kaito.cloudsigner;

import static org.junit.jupiter.api.Assertions.assertDoesNotThrow;
import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertThrows;

import java.util.Collections;
import java.util.List;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.params.ParameterizedTest;
import org.junit.jupiter.params.provider.ValueSource;

class SignRequestTest {

    @Test
    void parsesValidRequest() {
        var request = SignRequest.parse("""
                {"request_id": "123-1-abc", "files": ["app.exe", "lib/foo.dll"], "program_name": "My App"}""");
        assertEquals(new SignRequest("123-1-abc", List.of("app.exe", "lib/foo.dll"), "My App"), request);
        assertDoesNotThrow(() -> SignRequest.parse("{\"request_id\": \"r\", \"files\": [\"a\"]}"));
    }

    @ParameterizedTest
    @ValueSource(strings = {
        "", "[]", "not json", "{\"request_id\": \"r\", \"files\": [\"a\"], \"extra\": 1}",
        "{\"request_id\": \"r\", \"files\": \"a\"}", "{\"request_id\": \"r\"}",
    })
    void rejectsBadJson(String json) {
        assertThrows(IllegalArgumentException.class, () -> SignRequest.parse(json));
    }

    @ParameterizedTest
    @ValueSource(strings = {"", "/abs", "../x", "a/../b", "a//b", "./a", "a/", "a\\b", "a\u0000b"})
    void rejectsBadFileNames(String name) {
        assertThrows(IllegalArgumentException.class, () -> new SignRequest("r", List.of(name), null).validate());
    }

    @ParameterizedTest
    @ValueSource(strings = {"", "../r", ".r", "r/s", "r s"})
    void rejectsBadRequestIds(String id) {
        assertThrows(IllegalArgumentException.class, () -> new SignRequest(id, List.of("a"), null).validate());
    }

    @Test
    void rejectsSharedBaseNamesAndBadCounts() {
        assertThrows(IllegalArgumentException.class, () -> new SignRequest("r", List.of("a", "a"), null).validate());
        assertThrows(IllegalArgumentException.class,
                () -> new SignRequest("r", List.of("x/app.exe", "y/app.exe"), null).validate());
        assertThrows(IllegalArgumentException.class, () -> new SignRequest("r", List.of(), null).validate());
        assertThrows(IllegalArgumentException.class, () -> new SignRequest("r", null, null).validate());
        assertThrows(IllegalArgumentException.class,
                () -> new SignRequest("r", Collections.nCopies(101, "a"), null).validate());
    }

    @Test
    void rejectsBadProgramName() {
        assertThrows(IllegalArgumentException.class, () -> new SignRequest("r", List.of("a"), "x\ny").validate());
        assertThrows(IllegalArgumentException.class,
                () -> new SignRequest("r", List.of("a"), "x".repeat(201)).validate());
    }
}
