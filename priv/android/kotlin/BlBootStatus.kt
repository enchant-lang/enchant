package io.beamlisp.android

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Button
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp

/** Observable startup state shown before BEAM renders its first screen.
 * Prevents the silent black-screen void during first-launch runtime extraction
 * and surfaces missing-runtime or early BEAM exit errors directly on screen.
 */
object BlBootStatus {
    val phase = mutableStateOf("Starting…")
    val progress = mutableStateOf<Int?>(null)
    val error = mutableStateOf<String?>(null)

    fun update(message: String, percent: Int? = null) {
        phase.value = message
        progress.value = percent
    }

    fun fail(message: String) {
        error.value = message
    }

    @Composable
    fun Overlay(onClose: () -> Unit) {
        val currentError by error
        val currentPhase by phase
        val currentProgress by progress
        Box(
            modifier = Modifier
                .fillMaxSize()
                .background(MaterialTheme.colorScheme.background)
                .padding(32.dp),
            contentAlignment = Alignment.Center,
        ) {
            Column(
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.Center,
                modifier = Modifier.fillMaxWidth(),
            ) {
                if (currentError != null) {
                    Text(
                        text = "Could not start app",
                        style = MaterialTheme.typography.titleLarge,
                        color = MaterialTheme.colorScheme.error,
                    )
                    Spacer(Modifier.height(12.dp))
                    Text(
                        text = currentError ?: "Unknown startup error",
                        style = MaterialTheme.typography.bodyMedium,
                        color = MaterialTheme.colorScheme.onBackground,
                    )
                    Spacer(Modifier.height(20.dp))
                    Button(onClick = onClose) {
                        Text("Close")
                    }
                } else {
                    Text(
                        text = currentPhase,
                        style = MaterialTheme.typography.bodyLarge,
                        color = MaterialTheme.colorScheme.onBackground,
                    )
                    if (currentProgress != null) {
                        Spacer(Modifier.height(12.dp))
                        val frac = ((currentProgress ?: 0).coerceIn(0, 100)) / 100f
                        LinearProgressIndicator(
                            progress = { frac },
                            modifier = Modifier.fillMaxWidth(0.7f),
                        )
                    }
                }
            }
        }
    }
}
