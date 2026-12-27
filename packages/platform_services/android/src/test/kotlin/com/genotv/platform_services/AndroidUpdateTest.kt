package com.genotv.platform_services

import kotlin.test.Test
import kotlin.test.assertEquals

internal class AndroidUpdateTest {
    @Test
    fun resolveAndroidUpdateTarget_mapsPhoneAndTvAbis() {
        assertEquals(
            "androidPhone",
            resolveAndroidUpdateTarget(isTelevision = false, supportedAbis = arrayOf("arm64-v8a")),
        )
        assertEquals(
            "androidTv64",
            resolveAndroidUpdateTarget(
                isTelevision = true,
                supportedAbis = arrayOf("arm64-v8a", "armeabi-v7a"),
            ),
        )
        assertEquals(
            "androidTv32",
            resolveAndroidUpdateTarget(
                isTelevision = true,
                supportedAbis = arrayOf("armeabi-v7a"),
            ),
        )
    }
}
