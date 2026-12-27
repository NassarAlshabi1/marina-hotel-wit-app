package com.marina.marina

import android.app.Application
import com.marina.marina.data.sync.AutoSyncEngine
import com.marina.marina.domain.util.HotelDayClock
import com.marina.marina.presentation.blacklist.BlacklistAlertService
import dagger.hilt.android.HiltAndroidApp
import javax.inject.Inject

@HiltAndroidApp
class MarinaApp : Application() {

    /**
     * ✅ (2026-09-25) محرك المزامنة التلقائية — يبدأ مع عملية التطبيق نفسها
     * (نظير main.dart::start() في مرجع Flutter): مراقب outbox يدفع كتابات
     * كل الشاشات تلقائياً، فحص D1 وسحب تزايدي عبر بوابة الساعة
     * عند دخول الواجهة وعودة الاتصال، واسترداد صفوف الانهيار.
     */
    @Inject lateinit var autoSyncEngine: AutoSyncEngine

    /**
     * تنبيهات Blacklist القائمة (فحص #2): استعادة بالUUID ومسح
     * النزلاء الحاليين عند بدء التطبيق؛ تُعرض شارةً في قائمة
     * الحجوزات وقائمةً في شاشة القائمة السوداء.
     */
    @Inject lateinit var blacklistAlertService: BlacklistAlertService

    /** مصدر اليوم الفندقي التفاعلي الواحد — يبدأ مع العملية. */
    @Inject lateinit var hotelDayClock: HotelDayClock

    override fun onCreate() {
        super.onCreate()
        // Initialize Firebase, Crashlytics, etc.
        hotelDayClock.refresh()
        autoSyncEngine.start()
        blacklistAlertService.initialize()
    }
}
