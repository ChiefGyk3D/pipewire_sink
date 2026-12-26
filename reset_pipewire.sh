#!/usr/bin/env bash
set -euo pipefail

LOG() { printf '%s %s\n' "$(date +'%F %T')" "$*"; }

# ============================================================================
# Configuration: Set these to exact sink names from `pactl list short sinks`
# or leave empty for auto-detection.
#
# Common use cases:
# - PRIMARY_SINK: Your main audio device (USB DAC, speakers, etc.)
# - SECONDARY_SINK: Additional output (HDMI monitor, capture card, etc.)
#
# Examples:
#   PRIMARY_SINK="alsa_output.usb-Manufacturer_Device.analog-stereo"
#   SECONDARY_SINK="alsa_output.pci-0000_00_1f.3.hdmi-stereo"
#
# Environment variables:
# - CLEAN_STATE=1: Force clean WirePlumber state files (use if devices won't appear)
# - RESET_USB=1: Enable USB device reset (disabled by default, requires sudo, may not fix all issues)
# ============================================================================
PRIMARY_SINK=""
SECONDARY_SINK=""

# Combined sink name and description (visible in audio settings)
COMBINED_SINK_NAME="combined_out"
COMBINED_SINK_DESCRIPTION="Combined Audio Output"

# Exclude specific devices from combined sink by matching patterns
# Add partial sink names, device IDs, or keywords to exclude
# Example: EXCLUDE_PATTERNS=("clock" "USB_Speaker_Clock" "dummy")
# To exclude your USB clock speaker, add patterns below:
# Common patterns: "Jieli_Technology", "USB_Speaker", etc.
EXCLUDE_PATTERNS=()

STATE_DIR="${XDG_RUNTIME_DIR:-/run/user/${UID}}"
MODULE_ID_FILE="${HOME}/.local/state/reset_pipewire_combined_module_id"

# Services we try to restart (some may not exist on every system)
SERVICES=(pipewire.socket pipewire.service pipewire-pulse.service wireplumber.service)

check_sample_rate_config() {
    # Check if 48kHz sample rate config exists, offer to install if missing
    local config_dir="${HOME}/.config/pipewire/pipewire.conf.d"
    local config_file="${config_dir}/99-custom-rate.conf"

    # Check current sample rates
    local mismatched=0
    if command -v pactl >/dev/null 2>&1 && pactl info >/dev/null 2>&1; then
        # Check if any sinks are not at 48000Hz
        if pactl list short sinks 2>/dev/null | grep -v "48000Hz" | grep -qE "[0-9]+Hz"; then
            mismatched=1
        fi
    fi

    # If config doesn't exist and we detected mismatched rates, create it
    if [ ! -f "$config_file" ] && [ $mismatched -eq 1 ]; then
        LOG "⚠️  Detected sample rate mismatch (not all devices at 48kHz)"
        LOG "   This can cause pitch shifting with HDMI capture cards!"
        LOG ""
        LOG "Creating 48kHz sample rate config at: $config_file"

        mkdir -p "$config_dir"
        cat >"$config_file" <<'EOF'
# Force 48kHz sample rate for all devices to prevent pitch shifting
# This is especially important for HDMI capture cards and mixed USB/PCI audio setups

context.properties = {
    default.clock.rate = 48000
    default.clock.allowed-rates = [ 48000 ]
}
EOF
        LOG "✓ Sample rate config created (will apply after PipeWire restart)"
    elif [ ! -f "$config_file" ]; then
        LOG "ℹ️  Tip: For best results, ensure all devices run at 48kHz"
        LOG "   Sample rate config template available in examples/99-custom-rate.conf"
    fi
}

reset_usb_audio_devices() {
    # Reset USB audio devices using sysfs (requires sudo)
    # NOTE: This doesn't actually fix RØDECaster stuck audio - physical replug required
    # Disabled by default to avoid sudo prompts/hangs

    # Must explicitly enable with RESET_USB=1
    if [ "${RESET_USB:-0}" != "1" ]; then
        return 0
    fi

    LOG "Resetting USB audio devices..."

    # Find USB audio devices by vendor/product ID
    local found_devices=0
    for device_path in /sys/bus/usb/devices/*; do
        if [ ! -f "$device_path/idVendor" ]; then
            continue
        fi

        local vid pid product
        vid=$(cat "$device_path/idVendor" 2>/dev/null || echo "")
        pid=$(cat "$device_path/idProduct" 2>/dev/null || echo "")
        product=$(cat "$device_path/product" 2>/dev/null || echo "unknown")

        # Check if this is an audio device (class 01 = Audio)
        # Or match known audio device vendors
        local is_audio=0
        if grep -q "01" "$device_path/bDeviceClass" 2>/dev/null ||
            grep -q "01" "$device_path"/*/bInterfaceClass 2>/dev/null ||
            echo "$product" | grep -qiE 'audio|rode|behringer|focusrite|scarlett|presonus|m-audio'; then
            is_audio=1
        fi

        if [ $is_audio -eq 1 ]; then
            found_devices=1
            LOG "Resetting USB audio device: $product (${vid}:${pid})"

            # Reset via sysfs authorize (requires sudo)
            if [ -w "$device_path/authorized" ] 2>/dev/null || sudo -n true 2>/dev/null; then
                echo 0 | sudo tee "$device_path/authorized" >/dev/null 2>&1 || true
                sleep 0.5
                echo 1 | sudo tee "$device_path/authorized" >/dev/null 2>&1 || true
                LOG "  Device reset via sysfs"
            else
                LOG "  Warning: No sudo access to reset device"
            fi
        fi
    done

    if [ $found_devices -eq 0 ]; then
        LOG "No USB audio devices found to reset"
        return 0
    fi

    sleep 2

    return 0
}

restart_via_systemd() {
    local existing=()
    for s in "${SERVICES[@]}"; do
        # `cat` checks the unit file exists; `status` returned nonzero for a
        # crashed/failed unit, which wrongly sent us down the pkill fallback
        # path exactly when systemd management was most needed.
        if systemctl --user cat "$s" >/dev/null 2>&1; then
            existing+=("$s")
        fi
    done

    if [ ${#existing[@]} -eq 0 ]; then
        LOG "No known PipeWire user services found to restart via systemd."
        return 1
    fi

    LOG "Restarting user services: ${existing[*]}"
    systemctl --user restart "${existing[@]}" || {
        LOG "systemd restart failed for: ${existing[*]}"
        return 1
    }

    LOG "systemd restart succeeded."
    return 0
}

fallback_kill_and_cleanup() {
    LOG "Falling back to kill + cleanup method."

    pkill -TERM -u "$USER" -x pipewire || true
    pkill -TERM -u "$USER" -x pipewire-pulse || true
    pkill -TERM -u "$USER" -x wireplumber || true
    sleep 1

    pkill -KILL -u "$USER" -x pipewire || true
    pkill -KILL -u "$USER" -x pipewire-pulse || true
    pkill -KILL -u "$USER" -x wireplumber || true

    LOG "Removing stale runtime sockets under ${STATE_DIR} (pipewire/pulse) ..."
    rm -rf "${STATE_DIR}"/pipewire* "${STATE_DIR}"/pulse* "${STATE_DIR}"/pw-* || true

    # Also clean WirePlumber state if requested or if state looks corrupted
    if [ "${CLEAN_STATE:-}" = "1" ] || [ ! -s "${HOME}/.local/state/wireplumber/default-nodes" ]; then
        LOG "Cleaning WirePlumber state files..."
        rm -f "${HOME}/.local/state/wireplumber/default-nodes" \
            "${HOME}/.local/state/wireplumber/default-routes" || true
    fi

    sleep 1

    LOG "Attempting to start services (if present) via systemd start."
    for s in "${SERVICES[@]}"; do
        if systemctl --user --quiet status "$s" >/dev/null 2>&1; then
            systemctl --user start "$s" || LOG "systemctl start $s failed (but continuing)."
        fi
    done
}

restore_analog_profiles() {
    LOG "Restoring analog profiles for USB audio devices..."

    # Wait for cards to be available
    sleep 1

    # Get all cards and set USB devices to analog-stereo profile (preferring duplex if available)
    while IFS= read -r card_line; do
        card_name=$(echo "$card_line" | awk '{print $2}')

        # Check if it's a USB card
        if echo "$card_name" | grep -q "usb-"; then
            # Try to find best analog profile (preferring duplex with both analog input and output)
            local best_profile=""

            # First choice: analog duplex (input+output both analog)
            if pactl list cards 2>/dev/null | grep -A 50 "Name: $card_name" | grep -q "output:analog-stereo+input:analog-stereo:"; then
                best_profile="output:analog-stereo+input:analog-stereo"
            # Second choice: analog output only
            elif pactl list cards 2>/dev/null | grep -A 50 "Name: $card_name" | grep -q "output:analog-stereo:"; then
                best_profile="output:analog-stereo"
            fi

            if [ -n "$best_profile" ]; then
                LOG "  Setting $card_name to $best_profile profile"
                pactl set-card-profile "$card_name" "$best_profile" 2>/dev/null ||
                    LOG "  Warning: Could not set profile for $card_name"

                # Update WirePlumber's saved preference to lock this profile
                local state_dir="${XDG_STATE_HOME:-$HOME/.local/state}/wireplumber"
                local profile_file="$state_dir/default-profile"
                if [ -f "$profile_file" ]; then
                    # Remove any existing entry for this card and add the new one
                    sed -i "/^$card_name=/d" "$profile_file" 2>/dev/null || true
                    echo "$card_name=$best_profile" >>"$profile_file"
                    LOG "  Saved profile preference to WirePlumber state"
                fi
            else
                LOG "  $card_name does not have analog-stereo profile, skipping"
            fi
        fi
    done < <(pactl list short cards 2>/dev/null)

    # Wait for profile changes to propagate
    sleep 1
}

disable_excluded_devices() {
    # Disable excluded devices by setting their card profile to "off"
    # This prevents PipeWire from creating sinks for them at all
    if [ ${#EXCLUDE_PATTERNS[@]} -eq 0 ]; then
        return
    fi

    LOG "Disabling excluded audio devices..."
    while IFS= read -r card_name; do
        for pattern in "${EXCLUDE_PATTERNS[@]}"; do
            if [[ "$card_name" == *"$pattern"* ]]; then
                LOG "  Disabling card '$card_name' (matches pattern '$pattern')"
                pactl set-card-profile "$card_name" off 2>/dev/null || true

                # Save to WirePlumber state so it persists
                local profile_file="${HOME}/.local/state/wireplumber/default-profile"
                if [ -f "$profile_file" ]; then
                    sed -i "/^$card_name=/d" "$profile_file" 2>/dev/null || true
                    echo "$card_name=off" >>"$profile_file"
                fi
                break
            fi
        done
    done < <(pactl list short cards 2>/dev/null | awk '{print $2}')

    sleep 1
}

detect_sinks() {
    # Produce a list of sink names (second column), excluding dummy sinks
    # and the combined sink itself (it must never become its own slave)
    local all_sinks
    mapfile -t all_sinks < <(pactl list short sinks 2>/dev/null | awk '{print $2}' | grep -v "auto_null" | grep -v "dummy" | grep -vx "${COMBINED_SINK_NAME}")

    # Filter out excluded patterns
    sinks=()
    for sink in "${all_sinks[@]}"; do
        local excluded=0
        for pattern in "${EXCLUDE_PATTERNS[@]}"; do
            if [[ "$sink" == *"$pattern"* ]]; then
                LOG "Excluding sink '$sink' (matches pattern '$pattern')"
                excluded=1
                break
            fi
        done
        if [ $excluded -eq 0 ]; then
            sinks+=("$sink")
        fi
    done

    if [ ${#sinks[@]} -eq 0 ]; then
        LOG "No real sinks detected by pactl (excluding dummy/null/excluded sinks)."
        return 1
    fi

    if [ -z "${PRIMARY_SINK}" ]; then
        # Prefer USB audio devices first, then PCI
        for p in "usb" "pci"; do
            for s in "${sinks[@]}"; do
                if echo "$s" | grep -qi "$p"; then
                    PRIMARY_SINK="$s"
                    break 2
                fi
            done
        done
        # Fallback to first available sink
        if [ -z "${PRIMARY_SINK}" ]; then
            PRIMARY_SINK="${sinks[0]}"
        fi
    fi

    if [ -z "${SECONDARY_SINK}" ]; then
        # Prefer HDMI or PCI (non-USB) sinks for secondary
        for p in "hdmi" "pci" "analog"; do
            for s in "${sinks[@]}"; do
                if echo "$s" | grep -qi "$p" && [ "$s" != "$PRIMARY_SINK" ]; then
                    SECONDARY_SINK="$s"
                    break 2
                fi
            done
        done
        # Fallback to first sink that is not PRIMARY_SINK
        if [ -z "${SECONDARY_SINK}" ]; then
            for s in "${sinks[@]}"; do
                if [ "$s" != "$PRIMARY_SINK" ]; then
                    SECONDARY_SINK="$s"
                    break
                fi
            done
        fi
    fi

    LOG "Using PRIMARY_SINK=${PRIMARY_SINK}"
    LOG "Using SECONDARY_SINK=${SECONDARY_SINK}"
    return 0
}

unload_saved_module() {
    if [ -f "${MODULE_ID_FILE}" ]; then
        saved=$(<"${MODULE_ID_FILE}")
        if pactl list short modules | awk '{print $1}' | grep -qx -- "$saved"; then
            LOG "Unloading previous combine module id ${saved}..."
            pactl unload-module "$saved" || LOG "Failed to unload module $saved"
        fi
        rm -f "${MODULE_ID_FILE}"
    fi
}

combined_sink_present() {
    pactl list short sinks 2>/dev/null | awk '{print $2}' | grep -qx "${COMBINED_SINK_NAME}"
}

apply_defaults_and_volumes() {
    # Set all slave sinks to 100% volume and unmute them
    LOG "Setting slave sink volumes to 100%..."
    if [ -n "${PRIMARY_SINK}" ]; then
        pactl set-sink-volume "${PRIMARY_SINK}" 100% 2>/dev/null || LOG "  Warning: Could not set ${PRIMARY_SINK} volume"
        pactl set-sink-mute "${PRIMARY_SINK}" 0 2>/dev/null || true
    fi
    if [ -n "${SECONDARY_SINK}" ]; then
        pactl set-sink-volume "${SECONDARY_SINK}" 100% 2>/dev/null || LOG "  Warning: Could not set ${SECONDARY_SINK} volume"
        pactl set-sink-mute "${SECONDARY_SINK}" 0 2>/dev/null || true
    fi

    # Set combined sink to 100% volume
    LOG "Setting combined sink volume to 100%..."
    pactl set-sink-volume "${COMBINED_SINK_NAME}" 100% 2>/dev/null || LOG "  Warning: Could not set combined sink volume"
    pactl set-sink-mute "${COMBINED_SINK_NAME}" 0 2>/dev/null || true

    pactl set-default-sink "${COMBINED_SINK_NAME}" || LOG "Failed to set default sink (non-fatal)"

    # Use the first USB HiFi mic, analog, or digital input.
    LOG "Setting default input source..."
    usb_source=$(pactl list short sources 2>/dev/null |
        awk '{print $2}' | grep "^alsa_input" |
        grep -E "usb-.*(HiFi__Mic__source|analog-stereo|iec958-stereo)" | head -1) || true
    if [ -n "$usb_source" ]; then
        LOG "  Setting default source to: $usb_source"
        pactl set-default-source "$usb_source" 2>/dev/null || LOG "  Warning: Could not set default source"
    else
        LOG "  No USB input source found, keeping current default"
    fi

    # Re-applying volumes after profile operations to ensure they persist
    LOG "Re-applying volumes to all sinks and sources..."
    sleep 1
    # Set all hardware sinks to 100%
    while IFS= read -r sink_name; do
        if [ -n "$sink_name" ] && [ "$sink_name" != "${COMBINED_SINK_NAME}" ]; then
            pactl set-sink-volume "$sink_name" 100% 2>/dev/null || true
            pactl set-sink-mute "$sink_name" 0 2>/dev/null || true
        fi
    done < <(pactl list short sinks 2>/dev/null | awk '{print $2}' | grep -v "auto_null\|dummy")

    # Extra pass for HDMI devices (they can initialize slowly)
    while IFS= read -r sink_name; do
        if [ -n "$sink_name" ]; then
            pactl set-sink-volume "$sink_name" 100% 2>/dev/null || true
            pactl set-sink-mute "$sink_name" 0 2>/dev/null || true
        fi
    done < <(pactl list short sinks 2>/dev/null | awk '{print $2}' | grep -i "hdmi")

    # Mute excluded devices (workaround for PipeWire combine-sink bug)
    for pattern in "${EXCLUDE_PATTERNS[@]}"; do
        while IFS= read -r sink_name; do
            if [ -n "$sink_name" ] && [[ "$sink_name" == *"$pattern"* ]]; then
                LOG "  Muting excluded device: $sink_name"
                pactl set-sink-mute "$sink_name" 1 2>/dev/null || true
                pactl set-sink-volume "$sink_name" 0% 2>/dev/null || true
            fi
        done < <(pactl list short sinks 2>/dev/null | awk '{print $2}')
    done

    # Set combined sink to 100%
    pactl set-sink-volume "${COMBINED_SINK_NAME}" 100% 2>/dev/null || true
    pactl set-sink-mute "${COMBINED_SINK_NAME}" 0 2>/dev/null || true

    # Set all input sources (microphones) to 100%
    while IFS= read -r source_name; do
        if [ -n "$source_name" ] && [[ ! "$source_name" =~ \.monitor$ ]]; then
            pactl set-source-volume "$source_name" 100% 2>/dev/null || true
            pactl set-source-mute "$source_name" 0 2>/dev/null || true
        fi
    done < <(pactl list short sources 2>/dev/null | awk '{print $2}' | grep "alsa_input")

    LOG "Combined sink configured and set as default"
}

load_combined() {
    if ! command -v pactl >/dev/null 2>&1; then
        LOG "pactl not found; skipping combined sink creation."
        return 0
    fi

    # Native declarative combined sink: when 60-combined-sink.conf is
    # installed, the PipeWire core creates combined_out itself and reattaches
    # slaves on hotplug. Never stack the legacy pulse module on top of it.
    if [ -f "${HOME}/.config/pipewire/pipewire.conf.d/60-combined-sink.conf" ]; then
        LOG "Native combined sink config detected; waiting for ${COMBINED_SINK_NAME}..."
        local n=0
        while [ $n -lt 15 ]; do
            combined_sink_present && break
            sleep 1
            n=$((n + 1))
        done
        unload_saved_module # clean up any leftover legacy pulse combine module
        if combined_sink_present; then
            LOG "Native combined sink is present (created by PipeWire core)."
            detect_sinks || true
            apply_defaults_and_volumes
            return 0
        fi
        LOG "WARNING: native combined sink did not appear after 15s."
        LOG "  Check 60-combined-sink.conf stream.rules against 'pactl list short sinks'."
        LOG "  Falling back to legacy pulse module for this session."
    fi

    detect_sinks || return 1

    # verify sinks exist (skip empty sinks)
    for s in "$PRIMARY_SINK" "$SECONDARY_SINK"; do
        if [ -n "$s" ]; then
            if ! pactl list short sinks | awk '{print $2}' | grep -Fxq -- "$s"; then
                LOG "Sink $s not present; aborting combined sink creation."
                return 1
            fi
        fi
    done

    # Must have at least two sinks for a combined sink
    if [ -z "$SECONDARY_SINK" ]; then
        LOG "No secondary sink available; need at least 2 sinks for combined output."
        return 1
    fi

    unload_saved_module

    LOG "Loading module-combine-sink with slaves ${PRIMARY_SINK},${SECONDARY_SINK}..."
    set +e
    out=$(pactl load-module module-combine-sink \
        sink_name="${COMBINED_SINK_NAME}" \
        sink_properties=device.description="${COMBINED_SINK_DESCRIPTION}" \
        slaves="${PRIMARY_SINK},${SECONDARY_SINK}" \
        channels=2 \
        rate=48000 \
        adjust_time=10 resample_method=soxr-vhq 2>&1)
    rc=$?
    set -e
    if [ $rc -ne 0 ]; then
        LOG "Failed to load combine module: ${out}"
        return 1
    fi

    mid=$(printf '%s' "$out" | awk '/^[0-9]+/ {print $1}') || true
    if [ -n "$mid" ]; then
        mkdir -p "$(dirname "${MODULE_ID_FILE}")"
        printf '%s' "$mid" >"${MODULE_ID_FILE}"
        LOG "Loaded combine module id=${mid} (saved to ${MODULE_ID_FILE})."

        # NOTE: Profile toggling removed - it was breaking the duplex analog profile set by restore_analog_profiles()
        # and causing volumes to reset. The analog profile is now locked via WirePlumber's saved preferences.
        apply_defaults_and_volumes
    else
        LOG "Loaded module returned unexpected output: $out"
    fi
}

main() {
    LOG "=== reset_pipewire: start ==="

    # Optionally reset USB audio devices if they're stuck
    reset_usb_audio_devices

    if restart_via_systemd; then
        LOG "systemd restart path completed."
    else
        LOG "systemd restart not available or failed; using fallback."
        fallback_kill_and_cleanup
    fi

    # Wait longer for sinks to appear after restart
    LOG "Waiting for audio sinks to become available..."
    sleep 3

    # Check and install sample rate config if needed (after restart so we can detect mismatches)
    check_sample_rate_config

    # Restore analog profiles for USB devices (they often default to digital)
    restore_analog_profiles

    # Disable excluded devices completely (prevents PipeWire from creating sinks)
    disable_excluded_devices

    # Retry sink detection a few times if needed
    local max_retries=10
    local i=1
    while [ $i -le $max_retries ]; do
        # Check for hardware sinks (alsa_output) excluding dummy/null
        hw_sinks=$(pactl list short sinks 2>/dev/null | grep "alsa_output" | grep -v "auto_null" | wc -l || echo "0")

        # If pactl fails completely, wait and retry
        if ! pactl info >/dev/null 2>&1; then
            LOG "Waiting for PipeWire to be ready (attempt $i/$max_retries)..."
            sleep 2
            i=$((i + 1))
            continue
        fi

        if [ "$hw_sinks" -ge 2 ]; then
            LOG "Hardware audio sinks detected ($hw_sinks devices)."
            break
        fi

        if [ $i -eq $max_retries ]; then
            LOG "WARNING: Only $hw_sinks hardware sink(s) found after $max_retries attempts."
            LOG "You may need to run with CLEAN_STATE=1 or check hardware connections."
            break
        fi

        LOG "Waiting for hardware audio sinks (attempt $i/$max_retries, found $hw_sinks)..."
        sleep 2
        i=$((i + 1))
    done

    load_combined || LOG "Combined sink creation failed (non-fatal)."

    # Show status summary
    LOG ""
    LOG "Audio devices status:"
    pactl list short sinks 2>/dev/null | while read -r _ name _ _ _ _ state; do
        device_short=$(echo "$name" | sed 's/alsa_output\.//' | cut -d'.' -f1 | head -c 40)
        LOG "  [$state] $device_short"
    done

    if pactl list short sinks 2>/dev/null | grep -q "SUSPENDED"; then
        LOG ""
        LOG "Note: SUSPENDED devices are ready to use (power-saving mode)."
        LOG "      They automatically wake when audio plays."
    fi

    # Try to reconnect common applications
    LOG ""
    LOG "Attempting to reconnect audio applications..."

    # Move all sink inputs to the new default sink to force reconnection
    if command -v pactl >/dev/null 2>&1; then
        default_sink=$(pactl info 2>/dev/null | grep "Default Sink:" | cut -d' ' -f3)
        if [ -n "$default_sink" ]; then
            local moved_count=0
            pactl list short sink-inputs 2>/dev/null | while read -r input_id rest; do
                if pactl move-sink-input "$input_id" "$default_sink" 2>/dev/null; then
                    moved_count=$((moved_count + 1))
                fi
            done
            [ $moved_count -gt 0 ] && LOG "  Moved $moved_count audio stream(s) to new default sink"
        fi
    fi

    # Find and send SIGUSR1 to Firefox (tells it to reconnect audio)
    if pgrep -x firefox >/dev/null 2>&1; then
        pkill -SIGUSR1 firefox 2>/dev/null && LOG "  Signaled Firefox to reconnect audio"
        LOG "  Note: Firefox may require reload/restart for audio to work"
    fi

    # Chrome/Chromium usually auto-reconnect, but we can try
    pgrep -x chrome >/dev/null 2>&1 && LOG "  Chrome detected (usually auto-reconnects)" || true
    pgrep -x chromium >/dev/null 2>&1 && LOG "  Chromium detected (usually auto-reconnects)" || true

    LOG ""
    LOG "If applications still have no audio:"
    LOG "  - Firefox: Reload tab (Ctrl+R) or restart browser"
    LOG "  - Chrome/Chromium: Usually auto-reconnects, try reloading tab"
    LOG "  - Other apps: Restart the application"

    # Final volume enforcement - set everything to 100% one more time
    # Wait a bit longer for HDMI devices which can be slow to initialize
    LOG ""
    LOG "Final volume enforcement (setting all devices to 100%)..."
    sleep 2

    # Helper to check exclusions
    is_excluded() {
        local sink="$1"
        for pattern in "${EXCLUDE_PATTERNS[@]}"; do
            if [[ "$sink" == *"$pattern"* ]]; then
                return 0 # Excluded
            fi
        done
        return 1 # Not excluded
    }

    # First pass - all sinks (respecting exclusions)
    while IFS= read -r sink_name; do
        if [ -n "$sink_name" ]; then
            if is_excluded "$sink_name"; then
                LOG "  Muting excluded device: $sink_name"
                pactl set-sink-mute "$sink_name" 1 2>/dev/null || true
                pactl set-sink-volume "$sink_name" 0% 2>/dev/null || true
            else
                pactl set-sink-volume "$sink_name" 100% 2>/dev/null || true
                pactl set-sink-mute "$sink_name" 0 2>/dev/null || true
            fi
        fi
    done < <(pactl list short sinks 2>/dev/null | awk '{print $2}' | grep -v "auto_null\|dummy")

    # Second pass specifically for HDMI devices (they can be slow)
    sleep 1
    while IFS= read -r sink_name; do
        if [ -n "$sink_name" ]; then
            LOG "  Setting HDMI device $sink_name to 100%"
            pactl set-sink-volume "$sink_name" 100% 2>/dev/null || true
            pactl set-sink-mute "$sink_name" 0 2>/dev/null || true
        fi
    done < <(pactl list short sinks 2>/dev/null | awk '{print $2}' | grep -i "hdmi")

    while IFS= read -r source_name; do
        if [ -n "$source_name" ] && [[ ! "$source_name" =~ \.monitor$ ]]; then
            pactl set-source-volume "$source_name" 100% 2>/dev/null || true
            pactl set-source-mute "$source_name" 0 2>/dev/null || true
        fi
    done < <(pactl list short sources 2>/dev/null | awk '{print $2}' | grep "alsa_input")

    LOG ""
    LOG "=== reset_pipewire: done ==="
}

main "$@"
