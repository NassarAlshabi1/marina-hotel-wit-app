package com.marina.marina.domain.model

/**
 * كتالوج الصلاحيات الموحّد — نظير `permission_catalog.dart`:
 * 13 وحدة × 4 عمليات أساسية، ومفاتيح التخزين لم تتغير (`module` قديم
 * يمنح الوحدة كلها، أو `module.action` دقيق) فالحسابات الحالية
 * المتزامنة عبر `app_users.permissions` تبقى متوافقة بين Dart وKotlin.
 *
 * إضافة المالك (2026-12-16): عمليتان خاصتان حساسيتان للمدفوعات فقط —
 * `payments.void` (إلغاء دفعة) و`payments.discount` (خصم) — بنفس صيغة
 * `module.action` فلا ينكسر JSON المتزامن؛ عميل Dart القديم قد يتجاهل
 * المفتاحين (أو يُسقطهما إن نقّى عند الحفظ) لكنه لا يتعطل بهما.
 * قواعد منحهما الضمني موثقة في [AuthUser.canVoidPayments] و
 * [AuthUser.canDiscountPayments]: لا يمنحهما مفتاح `payments` القديم
 * ولا `payments.delete` ضمنياً — منح صريح أو مدير/`all` فقط (مع بقاء
 * قيد الدور الإداري القديم لإلغاء الدفعة توافقاً).
 *
 * ربط البوابات الناقصة (2026-12-16): أربع عمليات خاصة أخرى بنفس
 * الصيغة — `debts.settle` (سداد دين)، `employees.withdraw`
 * (سلفة/سحب موظف)، `notes.complete` (إنجاز ملاحظة)،
 * `bookings.checkout` (تسجيل مغادرة من المدفوعات). قواعد منحها
 * الضمني موثقة في [AuthUser] عند كل بوابة؛ القاعدة العامة: مفتاح
 * الوحدة القديم وحده لا يمنح أياً منها لغير الإداري.
 */
object PermissionCatalog {

    data class Module(val key: String, val label: String)
    data class Action(val key: String, val label: String, val shortLabel: String)

    /** الترتيب منطقي لسير العمل اليومي كما في Dart (الإعدادات أخيراً — حساسة). */
    val modules: List<Module> = listOf(
        Module("dashboard", "لوحة التحكم"),
        Module("rooms", "الغرف"),
        Module("bookings", "الحجوزات"),
        Module("payments", "المدفوعات"),
        Module("debts", "الديون"),
        Module("expenses", "المصروفات"),
        Module("finance", "المالية"),
        Module("reports", "التقارير"),
        Module("inventory", "المخزون"),
        Module("employees", "الموظفون"),
        Module("notes", "الملاحظات"),
        Module("information", "المعلومية"),
        Module("settings", "الإعدادات")
    )

    val actions: List<Action> = listOf(
        Action("view", "عرض", "ع"),
        Action("create", "إضافة", "إ"),
        Action("update", "تعديل", "ت"),
        Action("delete", "حذف", "ح")
    )

    /** مفتاح إلغاء دفعة (void) — منح صريح فقط، انظر [AuthUser.canVoidPayments]. */
    const val PAYMENTS_VOID = "payments.void"

    /** مفتاح خصم مبلغ — منح صريح فقط، انظر [AuthUser.canDiscountPayments]. */
    const val PAYMENTS_DISCOUNT = "payments.discount"

    /** مفتاح سداد دين (كامل/جزئي) — انظر [AuthUser.canSettleDebts]. */
    const val DEBTS_SETTLE = "debts.settle"

    /** مفتاح سلفة/سحب/خصم موظف — منح صريح فقط، انظر [AuthUser.canWithdrawEmployee]. */
    const val EMPLOYEES_WITHDRAW = "employees.withdraw"

    /** مفتاح إنجاز ملاحظة (تعليمها مقروءة) — انظر [AuthUser.canCompleteNotes]. */
    const val NOTES_COMPLETE = "notes.complete"

    /** مفتاح تسجيل مغادرة (عادية/مبكرة) — انظر [AuthUser.canCheckoutBookings]. */
    const val BOOKINGS_CHECKOUT = "bookings.checkout"

    /**
     * عمليات خاصة بوحدة بعينها فوق الأربع الأساسية — حساسة وتُمنح
     * صراحةً برقائقها في المصفوفة، ولا تُورَث من مفتاح الوحدة القديم.
     */
    val specialActions: Map<String, List<Action>> = mapOf(
        "payments" to listOf(
            Action("void", "إلغاء دفعة", "ل"),
            Action("discount", "خصم", "خ")
        ),
        "debts" to listOf(
            Action("settle", "سداد دين", "سد")
        ),
        "employees" to listOf(
            Action("withdraw", "سلفة / سحب", "سل")
        ),
        "notes" to listOf(
            Action("complete", "إنجاز ملاحظة", "نج")
        ),
        "bookings" to listOf(
            Action("checkout", "تسجيل مغادرة", "مغ")
        )
    )

    /** كل عمليات وحدة: الأساسية ثم الخاصة بها إن وجدت. */
    fun actionsForModule(moduleKey: String): List<Action> =
        actions + specialActions[moduleKey].orEmpty()

    val moduleKeys: List<String> get() = modules.map { it.key }
    val actionKeys: List<String> get() = actions.map { it.key }

    fun keysForModule(moduleKey: String): List<String> =
        actionsForModule(moduleKey).map { "$moduleKey.${it.key}" }

    /** كل مفاتيح محرر الصلاحيات: مفاتيح الوحدات القديمة ثم الدقيقة لكل وحدة. */
    val editorKeys: List<String>
        get() = moduleKeys + modules.flatMap { keysForModule(it.key) }

    fun moduleLabel(key: String): String =
        modules.firstOrNull { it.key == key }?.label ?: key

    fun actionLabel(key: String): String =
        actions.firstOrNull { it.key == key }?.label
            ?: specialActions.values.flatten().firstOrNull { it.key == key }?.label
            ?: key

    /** تسمية عربية لأي مفتاح: قديم (`payments`) أو دقيق (`payments.view`). */
    fun labelFor(key: String): String {
        val dot = key.indexOf('.')
        if (dot < 0) return if (key == "all") "كل الصلاحيات" else moduleLabel(key)
        val module = key.substring(0, dot)
        val action = key.substring(dot + 1)
        // العملية الخاصة تسميتها كاملة بذاتها («إلغاء دفعة» لا «إلغاء دفعة المدفوعات»).
        specialActions[module]?.firstOrNull { it.key == action }?.let { return it.label }
        return "${actionLabel(action)} ${moduleLabel(module)}"
    }

    /**
     * ملخّص وحدة واحدة داخل مجموعة صلاحيات: «الكل» عند امتلاك مفتاح
     * الوحدة القديم أو `all` أو كل عمليات الوحدة (الأساسية والخاصة)،
     * وإلا أسماء العمليات المملوكة، وnull عند عدم امتلاك شيء منها.
     * ملاحظة: «الكل» بمفتاح الوحدة القديم لا تعني منح العمليات الخاصة
     * الحساسة (إلغاء دفعة/خصم/سداد/سلفة/إنجاز/مغادرة) — تلك بقواعدها
     * الموثقة في [AuthUser]؛ الملخّص يعكس مفتاح الوحدة كما في Dart.
     */
    fun moduleSummary(moduleKey: String, permissions: Set<String>): String? {
        if (moduleKey in permissions || "all" in permissions) return "الكل"
        val moduleActions = actionsForModule(moduleKey)
        val owned = moduleActions.filter { "$moduleKey.${it.key}" in permissions }.map { it.label }
        if (owned.isEmpty()) return null
        if (owned.size == moduleActions.size) return "الكل"
        return owned.joinToString("، ")
    }

    /** ملخّص كامل: سطر واحد لكل وحدة مملوكة (`الغرف: الكل`). */
    fun summarize(permissions: Set<String>): List<String> =
        modules.mapNotNull { module ->
            moduleSummary(module.key, permissions)?.let { "${module.label}: $it" }
        }

    /** ملخّص بسطر واحد للبطاقات: «كل الصلاحيات» أو الوحدات المملوكة أو «بدون صلاحيات». */
    fun summaryLine(permissions: Set<String>): String {
        if ("all" in permissions) return "كل الصلاحيات"
        val lines = summarize(permissions)
        return if (lines.isEmpty()) "بدون صلاحيات" else lines.joinToString(" · ")
    }

    /**
     * تنقية مجموعة صلاحيات قادمة من الواجهة/التخزين: مفاتيح معروفة فقط
     * (وحدة، أو وحدة.عملية معروفة، أو `all`) بلا تكرار وبترتيب الكتالوج،
     * فلا تتسلل مفاتيح غريبة إلى JSON المتزامن.
     */
    fun sanitize(permissions: Collection<String>): Set<String> {
        val known = editorKeys.toSet()
        val cleaned = permissions.map { it.trim() }.filter { it == "all" || it in known }.toSet()
        val ordered = LinkedHashSet<String>()
        if ("all" in cleaned) ordered.add("all")
        editorKeys.forEach { if (it in cleaned) ordered.add(it) }
        return ordered
    }
}

/**
 * حارسا منح الصلاحيات (2026-12-22):
 * 1) لا منح متجاوز: المانح لا يضيف مفتاحًا لا يملكه فعليًا
 *    ([AuthUser.canPerform]/دخول الوحدة/مدير) — الرفض `forbidden`
 *    دون أي تغيير. الإبقاء على مفتاح قائم أصلًا ليس منحًا جديدًا.
 * 2) لا مفتاح يتيم: مفتاح محذوف من الكتالوج وباقٍ في دور/طلب
 *    يُكشف صراحة قبل الحفظ/النشر بدل إسقاطه صامتًا في sanitize.
 */
object PermissionGrantGuard {

    /** مفاتيح غير معروفة للكتالوج الحالي (يتيمة بعد حذفها من الكود). */
    fun orphanKeys(permissions: Collection<String>): Set<String> {
        val known = PermissionCatalog.editorKeys.toSet()
        return permissions.map { it.trim() }
            .filter { it.isNotEmpty() && it != "all" && it !in known }
            .toSet()
    }

    /** يرمي عند وجود مفتاح يتيم — فحص قبل أي حفظ/نشر. */
    fun requireNoOrphans(permissions: Collection<String>) {
        val orphans = orphanKeys(permissions)
        require(orphans.isEmpty()) {
            "forbidden: صلاحيات يتيمة غير معروفة للكتالوج: ${orphans.sorted().joinToString(", ")}"
        }
    }

    /** هل يملك المانح هذا المفتاح فعليًا بقواعد [AuthUser]؟ */
    fun actorOwns(actor: AuthUser, key: String): Boolean {
        if (actor.isAdmin || "all" in actor.permissions) return true
        if (key == "all") return false
        val dot = key.indexOf('.')
        return if (dot < 0) actor.canAccessModule(key)
        else actor.canPerform(key.substring(0, dot), key.substring(dot + 1))
    }

    /**
     * المفاتيح الجديدة في [requested] التي لا يملكها المانح.
     * فارغة = المنح مسموح. الإزالة والإبقاء لا يحتاجان ملكية.
     */
    fun forbiddenGrants(
        actor: AuthUser,
        existing: Collection<String>,
        requested: Collection<String>
    ): Set<String> {
        val added = requested.map { it.trim() }.toSet() -
            existing.map { it.trim() }.toSet()
        return added.filterNot { actorOwns(actor, it) }.toSet()
    }

    /** يرمي `forbidden` عند منح متجاوز — قبل أي تغيير. */
    fun requireCanGrant(
        actor: AuthUser,
        existing: Collection<String>,
        requested: Collection<String>
    ) {
        requireNoOrphans(requested)
        val forbidden = forbiddenGrants(actor, existing, requested)
        require(forbidden.isEmpty()) {
            "forbidden: لا تملك منح: ${forbidden.sorted().joinToString(", ")}"
        }
    }
}

/** أنواع مستخدمي التطبيق كما في Dart (`settings_users.dart` + `_typeLabel`). */
object AppUserTypes {
    const val ADMIN = "admin"
    const val MANAGER = "manager"
    const val SUPERVISOR = "supervisor"
    const val ACCOUNTANT = "accountant"
    const val EMPLOYEE = "employee"

    /** أنواع حوار الإضافة في Dart (بلا admin — الترقية لمدير من حوار التعديل). */
    val addable: List<String> = listOf(EMPLOYEE, SUPERVISOR, ACCOUNTANT, MANAGER)

    /** أنواع حوار التعديل في Dart (admin = كل الصلاحيات أولاً). */
    val editable: List<String> = listOf(ADMIN, MANAGER, SUPERVISOR, ACCOUNTANT, EMPLOYEE)

    fun label(type: String): String = when (type.trim().lowercase()) {
        ADMIN -> "مدير"
        MANAGER -> "مدير فرعي"
        SUPERVISOR -> "مشرف"
        ACCOUNTANT -> "محاسب"
        EMPLOYEE -> "موظف"
        "" -> "مستخدم"
        else -> type
    }

    fun normalize(type: String?): String =
        type?.trim()?.lowercase()?.takeIf { it in editable } ?: EMPLOYEE
}
