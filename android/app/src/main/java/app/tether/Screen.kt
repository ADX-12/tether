package app.tether

import android.app.KeyguardManager
import android.app.admin.DeviceAdminReceiver
import android.app.admin.DevicePolicyManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.os.PowerManager
import app.tether.core.Refused

/** Android lets an app lock the screen only after the owner makes it a device admin. Tether asks for that one ability and no other. */
class LockAdmin : DeviceAdminReceiver()

/** Locks this phone or turns its screen on. Each call checks the outcome, so the Mac is told what really happened. */
object Screen {
    private fun admin(c: Context) = ComponentName(c, LockAdmin::class.java)
    private fun policy(c: Context) = c.getSystemService(DevicePolicyManager::class.java)

    fun canLock(c: Context) = policy(c).isAdminActive(admin(c))
    fun stopLocking(c: Context) = policy(c).removeActiveAdmin(admin(c))
    fun askToLock(c: Context): Intent = Intent(DevicePolicyManager.ACTION_ADD_DEVICE_ADMIN).putExtra(DevicePolicyManager.EXTRA_DEVICE_ADMIN, admin(c))
        .putExtra(DevicePolicyManager.EXTRA_ADD_EXPLANATION, "Lets your paired Mac lock this phone. Tether cannot unlock it, erase it or change your PIN.")

    /** Blocks for up to three seconds. Returns a remark for the Mac, if there is one. */
    fun lock(c: Context): String? {
        if (!canLock(c)) throw Refused("On the phone, open Tether > Settings and turn on Let the Mac lock this phone")
        val keys = c.getSystemService(KeyguardManager::class.java)
        val power = c.getSystemService(PowerManager::class.java)
        policy(c).lockNow()
        if (!waitFor { if (keys.isDeviceSecure) keys.isDeviceLocked else !power.isInteractive }) throw Refused("The phone did not lock")
        return if (keys.isDeviceSecure) null else "The phone's screen is off, but it has no PIN, pattern or password, so anyone can open it"
    }

    fun wake(c: Context) {
        val power = c.getSystemService(PowerManager::class.java)
        if (power.isInteractive) return
        // The replacement Android suggests needs a visible activity, which Tether does not have here.
        @Suppress("DEPRECATION")
        val lock = power.newWakeLock(PowerManager.SCREEN_BRIGHT_WAKE_LOCK or PowerManager.ACQUIRE_CAUSES_WAKEUP or PowerManager.ON_AFTER_RELEASE, "tether:screen")
        lock.acquire(5_000)
        if (!waitFor { power.isInteractive }) throw Refused("Android did not let Tether turn on the phone's screen. Allow it in Settings > Apps > Special app access > Turn screen on")
    }

    private fun waitFor(test: () -> Boolean): Boolean {
        repeat(30) { if (test()) return true; Thread.sleep(100) }
        return test()
    }
}
