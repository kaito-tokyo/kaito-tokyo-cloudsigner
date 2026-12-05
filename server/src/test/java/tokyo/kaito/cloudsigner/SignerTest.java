// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

package tokyo.kaito.cloudsigner;

import static org.junit.jupiter.api.Assertions.assertEquals;

import org.junit.jupiter.api.Test;

class SignerTest {

    @Test
    void firstSigningDoesNotWait() {
        assertEquals(0, Signer.nextTotpWindow(Long.MIN_VALUE));
    }

    @Test
    void nextSigningStartsInTheWindowAfterThePreviousEnded() {
        assertEquals(1_020_000_030_000L, Signer.nextTotpWindow(1_020_000_000_000L));
        assertEquals(1_020_000_030_000L, Signer.nextTotpWindow(1_020_000_029_999L));
        assertEquals(1_020_000_060_000L, Signer.nextTotpWindow(1_020_000_030_000L));
    }
}
