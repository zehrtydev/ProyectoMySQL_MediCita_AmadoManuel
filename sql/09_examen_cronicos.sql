-- =====================================================================
-- MediCita IPS · 09_examen_cronicos.sql
-- Examen · Programa de pacientes crónicos (hipertensión y diabetes)
--
-- Se ejecuta DESPUÉS de 01 a 08, sobre la base recién creada:
--   mysql -u root -p --force --default-character-set=utf8mb4 < sql/09_examen_cronicos.sql
-- Las sentencias que deben fallar van precedidas de "-- ⚠️ ESPERADO: ERROR <código>".
--
-- Fecha de corte: 2026-11-30 (la misma del proyecto). "Hasta el corte"
-- incluye todo ese día, por eso se compara con < '2026-12-01'.
--
-- Mapa de programas (RC-01). No hay tabla de programas: el programa es un
-- ENUM y su código CIE-10 se resuelve así en las consultas y en el
-- procedimiento:  HIPERTENSION -> I10   ·   DIABETES -> E11
--
-- Unidades de los indicadores (dependen SOLO del indicador, por eso no se
-- guardan en program_goals: ver README, 2FN):
--   PRESION_SISTOLICA / PRESION_DIASTOLICA -> mmHg · GLUCOSA_AYUNAS -> mg/dL
--   HBA1C -> %  · IMC -> kg/m²  · COLESTEROL_LDL -> mg/dL
-- =====================================================================

USE medicita_ips;


/* =====================================================================
   1. DDL
   ===================================================================== */

-- De la hija a la madre: alertas -> mediciones -> controles -> inscripciones -> metas.
DROP TABLE IF EXISTS program_alerts;
DROP TABLE IF EXISTS control_measurements;
DROP TABLE IF EXISTS program_controls;
DROP TABLE IF EXISTS program_enrollments;
DROP TABLE IF EXISTS program_goals;

-- Metas del comité: una por programa e indicador (RC-06).
-- Al menos un límite; si están los dos, el máximo es mayor que el mínimo.
CREATE TABLE program_goals (
    id BIGINT AUTO_INCREMENT PRIMARY KEY,
    program ENUM('HIPERTENSION', 'DIABETES') NOT NULL,
    indicator ENUM('PRESION_SISTOLICA', 'PRESION_DIASTOLICA', 'GLUCOSA_AYUNAS',
                   'HBA1C', 'IMC', 'COLESTEROL_LDL') NOT NULL,
    min_value DECIMAL(6,2) NULL CHECK (min_value > 0),
    max_value DECIMAL(6,2) NULL CHECK (max_value > 0),
    UNIQUE (program, indicator),
    CHECK (min_value IS NOT NULL OR max_value IS NOT NULL),
    CHECK (min_value IS NULL OR max_value IS NULL OR max_value > min_value)
);

-- Inscripciones (RC-02 a RC-05). Nada se borra: se egresa con fecha y motivo.
-- "Diagnóstico confirmado", "paciente activo" y "médico activo" miran
-- otras tablas: los valida sp_inscribir_paciente_cronico.
CREATE TABLE program_enrollments (
    id BIGINT AUTO_INCREMENT PRIMARY KEY,
    patient_id BIGINT NOT NULL,
    program ENUM('HIPERTENSION', 'DIABETES') NOT NULL,
    doctor_id BIGINT NOT NULL,
    enrollment_date DATE NOT NULL,
    control_interval_days SMALLINT NOT NULL CHECK (control_interval_days IN (30, 60, 90)),
    status ENUM('ACTIVA', 'EGRESADA') NOT NULL DEFAULT 'ACTIVA',
    discharge_date DATE NULL,
    discharge_reason ENUM('TRASLADO', 'DECISION_PROPIA', 'FALLECIMIENTO') NULL,
    -- RC-03: una inscripción por paciente y programa (sí puede estar en los dos).
    UNIQUE (patient_id, program),
    -- RC-05: EGRESADA <=> tiene fecha, y EGRESADA <=> tiene motivo.
    CHECK ((status = 'EGRESADA') = (discharge_date IS NOT NULL)),
    CHECK ((status = 'EGRESADA') = (discharge_reason IS NOT NULL)),
    CHECK (discharge_date IS NULL OR discharge_date >= enrollment_date),
    FOREIGN KEY (patient_id) REFERENCES patients(id),
    FOREIGN KEY (doctor_id) REFERENCES doctors(id)
);

-- Controles programados y su resultado (RC-07, RC-08).
-- encounter_id: la atención donde se hizo un control de MEDICINA; UNIQUE
-- porque una atención cuenta como máximo para un control.
CREATE TABLE program_controls (
    id BIGINT AUTO_INCREMENT PRIMARY KEY,
    enrollment_id BIGINT NOT NULL,
    scheduled_date DATE NOT NULL,
    control_type ENUM('ENFERMERIA', 'MEDICINA') NOT NULL DEFAULT 'ENFERMERIA',
    status ENUM('PROGRAMADO', 'REALIZADO', 'INCUMPLIDO', 'CANCELADO') NOT NULL DEFAULT 'PROGRAMADO',
    performed_at DATETIME NULL,
    encounter_id BIGINT NULL UNIQUE,
    notes VARCHAR(255) NULL,
    -- RC-08: una inscripción no tiene dos controles el mismo día.
    UNIQUE (enrollment_id, scheduled_date),
    -- RC-07: fecha y hora de realización si y solo si está REALIZADO.
    CHECK ((status = 'REALIZADO') = (performed_at IS NOT NULL)),
    -- Solo un control de MEDICINA se enlaza con una atención médica.
    CHECK (encounter_id IS NULL OR control_type = 'MEDICINA'),
    FOREIGN KEY (enrollment_id) REFERENCES program_enrollments(id),
    FOREIGN KEY (encounter_id) REFERENCES encounters(id)
);

-- Mediciones de cada control (RC-09).
-- 3FN: "fuera de meta" NO se guarda; se calcula comparando con program_goals.
-- "Solo en controles REALIZADOS" mira otra tabla: lo hace el trigger.
CREATE TABLE control_measurements (
    id BIGINT AUTO_INCREMENT PRIMARY KEY,
    control_id BIGINT NOT NULL,
    indicator ENUM('PRESION_SISTOLICA', 'PRESION_DIASTOLICA', 'GLUCOSA_AYUNAS',
                   'HBA1C', 'IMC', 'COLESTEROL_LDL') NOT NULL,
    measured_value DECIMAL(6,2) NOT NULL CHECK (measured_value > 0),
    UNIQUE (control_id, indicator),
    FOREIGN KEY (control_id) REFERENCES program_controls(id)
);

-- Alertas y su gestión (RC-10 a RC-12).
-- Arco exclusivo: FUERA_DE_META apunta a la medición (de ahí se llega a la
-- inscripción: medición -> control -> inscripción) y SIN_CONTROL apunta a
-- la inscripción. Guardar enrollment_id también en las FUERA_DE_META sería
-- una dependencia transitiva (3FN). UNIQUE: una alerta por medición.
CREATE TABLE program_alerts (
    id BIGINT AUTO_INCREMENT PRIMARY KEY,
    alert_type ENUM('FUERA_DE_META', 'SIN_CONTROL') NOT NULL,
    measurement_id BIGINT NULL UNIQUE,
    enrollment_id BIGINT NULL,
    generated_at DATETIME NOT NULL,
    detail VARCHAR(255) NOT NULL,
    status ENUM('ABIERTA', 'GESTIONADA') NOT NULL DEFAULT 'ABIERTA',
    managed_at DATETIME NULL,
    management_note VARCHAR(255) NULL,
    -- RC-12: solo las FUERA_DE_META apuntan a una medición (y todas lo hacen).
    CHECK ((alert_type = 'FUERA_DE_META') = (measurement_id IS NOT NULL)),
    CHECK ((alert_type = 'SIN_CONTROL') = (enrollment_id IS NOT NULL)),
    -- RC-12: GESTIONADA <=> tiene fecha de gestión, y no antes de generarse.
    CHECK ((status = 'GESTIONADA') = (managed_at IS NOT NULL)),
    CHECK (managed_at IS NULL OR managed_at >= generated_at),
    FOREIGN KEY (measurement_id) REFERENCES control_measurements(id),
    FOREIGN KEY (enrollment_id) REFERENCES program_enrollments(id)
);

-- Verificación: 43 tablas del proyecto + 5 nuevas = 48.
SELECT COUNT(*) AS total_tablas
FROM information_schema.tables
WHERE table_schema = 'medicita_ips' AND table_type = 'BASE TABLE';


/* =====================================================================
   2. DML
   ===================================================================== */

-- ---------------------------------------------------------------------
-- 2.1 Metas aprobadas por el comité (las 10 de la entrevista, tal cual).
-- ---------------------------------------------------------------------
INSERT INTO program_goals (program, indicator, min_value, max_value) VALUES
    ('HIPERTENSION', 'PRESION_SISTOLICA',  NULL, 139),
    ('HIPERTENSION', 'PRESION_DIASTOLICA', NULL, 89),
    ('HIPERTENSION', 'IMC',                18.5, 24.9),
    ('HIPERTENSION', 'COLESTEROL_LDL',     NULL, 129),
    ('DIABETES',     'GLUCOSA_AYUNAS',     80,   130),
    ('DIABETES',     'HBA1C',              NULL, 6.9),
    ('DIABETES',     'PRESION_SISTOLICA',  NULL, 139),
    ('DIABETES',     'PRESION_DIASTOLICA', NULL, 89),
    ('DIABETES',     'IMC',                18.5, 24.9),
    ('DIABETES',     'COLESTEROL_LDL',     NULL, 99);

-- ---------------------------------------------------------------------
-- 2.2 Búsqueda activa: diagnósticos SECUNDARIOS agregados a atenciones que
-- ya existen (único cambio permitido en tablas existentes). Salieron de la
-- revisión de historias de la Dra. Ortiz:
--   · Luz Marina Plata (11): diabética, también hipertensa -> I10 en las
--     atenciones 50 (2026-10-08) y 87 (2026-11-05).
--   · Diego Pinzón (20): hipertenso nunca codificado -> I10 en 74 (2026-10-27)
--     y 101 (2026-11-17).
--   · Gabriel Rojas (23): ya tenía I10; además diabético -> E11 en 51 (2026-10-08).
-- El NOT EXISTS evita duplicar si el script se vuelve a ejecutar.
-- ---------------------------------------------------------------------
SELECT ed.encounter_id, c.code, ed.is_primary
FROM encounter_diagnoses ed
JOIN cie10_codes c ON c.id = ed.cie10_id
WHERE ed.encounter_id IN (50, 51, 74, 87, 101)
ORDER BY ed.encounter_id, c.code;

INSERT INTO encounter_diagnoses (encounter_id, cie10_id, is_primary)
SELECT b.encounter_id, c.id, FALSE
FROM (SELECT 50 AS encounter_id, 'I10' AS code
      UNION ALL SELECT 87,  'I10'
      UNION ALL SELECT 74,  'I10'
      UNION ALL SELECT 101, 'I10'
      UNION ALL SELECT 51,  'E11') AS b
JOIN cie10_codes c ON c.code = b.code
WHERE NOT EXISTS (SELECT 1 FROM encounter_diagnoses ed
                  WHERE ed.encounter_id = b.encounter_id AND ed.cie10_id = c.id);

SELECT ed.encounter_id, c.code, ed.is_primary
FROM encounter_diagnoses ed
JOIN cie10_codes c ON c.id = ed.cie10_id
WHERE ed.encounter_id IN (50, 51, 74, 87, 101)
ORDER BY ed.encounter_id, c.code;

-- ---------------------------------------------------------------------
-- 2.3 Inscripciones (12). Todas con el diagnóstico confirmado en una
-- atención de ese día o anterior y médico tratante activo.
--   · José Luis (2) y Hernando (18) están en los dos programas (RC-03).
--   · Carmen Rosa (5) EGRESADA por decisión propia (RC-05).
--   · Gabriel (23) y Luz Marina (11, hipertensión) quedan SIN inscribir
--     para la consulta 4 y el procedimiento.
-- id: 1 Rosa HTA · 2 José HTA · 3 Gloria HTA · 4 Pedro HTA · 5 Carmen HTA
--     6 Hernando HTA · 7 Diego HTA · 8 José DM · 9 Luz Marina DM
--     10 Paula DM · 11 Hernando DM · 12 Natalia DM
-- ---------------------------------------------------------------------
INSERT INTO program_enrollments (patient_id, program, doctor_id, enrollment_date,
                                 control_interval_days, status, discharge_date, discharge_reason) VALUES
    (1,  'HIPERTENSION', 7,  '2026-09-28', 30, 'ACTIVA',   NULL,         NULL),
    (2,  'HIPERTENSION', 1,  '2026-09-23', 30, 'ACTIVA',   NULL,         NULL),
    (7,  'HIPERTENSION', 4,  '2026-09-12', 30, 'ACTIVA',   NULL,         NULL),
    (8,  'HIPERTENSION', 7,  '2026-09-17', 60, 'ACTIVA',   NULL,         NULL),
    (15, 'HIPERTENSION', 7,  '2026-09-21', 90, 'EGRESADA', '2026-11-20', 'DECISION_PROPIA'),
    (18, 'HIPERTENSION', 1,  '2026-09-08', 30, 'ACTIVA',   NULL,         NULL),
    (20, 'HIPERTENSION', 5,  '2026-10-27', 30, 'ACTIVA',   NULL,         NULL),
    (2,  'DIABETES',     10, '2026-09-23', 60, 'ACTIVA',   NULL,         NULL),
    (11, 'DIABETES',     10, '2026-10-08', 30, 'ACTIVA',   NULL,         NULL),
    (17, 'DIABETES',     10, '2026-10-09', 90, 'ACTIVA',   NULL,         NULL),
    (18, 'DIABETES',     3,  '2026-09-24', 30, 'ACTIVA',   NULL,         NULL),
    (22, 'DIABETES',     10, '2026-09-24', 30, 'ACTIVA',   NULL,         NULL);

-- ---------------------------------------------------------------------
-- 2.4 Controles (30), en los 4 estados.
--   · 19 (Diego, 2026-11-26) sigue PROGRAMADO con fecha anterior al corte:
--     lo pasa a INCUMPLIDO el evento.
--   · 2, 8, 14 y 22 son de MEDICINA y están enlazados con la atención del
--     mismo paciente donde se hicieron (RC-08).
--   · 3, 7, 18, 23, 27 y 30 siguen PROGRAMADO en diciembre (consulta 1).
--   · 10 (Gloria, 2026-11-30) se usa para probar el trigger.
-- ---------------------------------------------------------------------
INSERT INTO program_controls (enrollment_id, scheduled_date, control_type, status,
                              performed_at, encounter_id, notes) VALUES
    -- 1 · Rosa Elena, hipertensión (30 días)
    (1,  '2026-10-28', 'ENFERMERIA', 'REALIZADO',  '2026-10-28 08:30:00', NULL, NULL),
    (1,  '2026-11-27', 'MEDICINA',   'REALIZADO',  '2026-11-27 10:45:00', 114,  'Control hecho dentro de la consulta de medicina general'),
    (1,  '2026-12-28', 'MEDICINA',   'PROGRAMADO', NULL,                  NULL, NULL),
    -- 2 · José Luis, hipertensión (30 días)
    (2,  '2026-10-23', 'ENFERMERIA', 'REALIZADO',  '2026-10-23 07:50:00', NULL, NULL),
    (2,  '2026-11-18', 'ENFERMERIA', 'CANCELADO',  NULL,                  NULL, 'El paciente pidió cambiar la fecha'),
    (2,  '2026-11-20', 'ENFERMERIA', 'REALIZADO',  '2026-11-20 08:15:00', NULL, NULL),
    (2,  '2026-12-21', 'ENFERMERIA', 'PROGRAMADO', NULL,                  NULL, NULL),
    -- 3 · Gloria Inés, hipertensión (30 días): atrasada con controles
    (3,  '2026-10-13', 'MEDICINA',   'REALIZADO',  '2026-10-13 08:40:00', 56,   'Control hecho dentro de la consulta de medicina general'),
    (3,  '2026-11-12', 'ENFERMERIA', 'INCUMPLIDO', NULL,                  NULL, 'No asistió'),
    (3,  '2026-11-30', 'ENFERMERIA', 'PROGRAMADO', NULL,                  NULL, 'Reprogramado después de la llamada del 13 de noviembre'),
    -- 4 · Pedro Antonio, hipertensión (60 días)
    (4,  '2026-11-16', 'ENFERMERIA', 'INCUMPLIDO', NULL,                  NULL, 'No asistió'),
    (4,  '2026-11-28', 'ENFERMERIA', 'REALIZADO',  '2026-11-28 09:10:00', NULL, NULL),
    (4,  '2027-01-27', 'ENFERMERIA', 'PROGRAMADO', NULL,                  NULL, NULL),
    -- 5 · Carmen Rosa, hipertensión (90 días): egresada
    (5,  '2026-10-21', 'MEDICINA',   'REALIZADO',  '2026-10-21 14:55:00', 65,   'Control hecho dentro de la consulta de medicina general'),
    (5,  '2026-12-20', 'ENFERMERIA', 'CANCELADO',  NULL,                  NULL, 'Egresó del programa por decisión propia'),
    -- 6 · Hernando, hipertensión (30 días)
    (6,  '2026-10-08', 'ENFERMERIA', 'REALIZADO',  '2026-10-08 09:00:00', NULL, NULL),
    (6,  '2026-11-07', 'ENFERMERIA', 'REALIZADO',  '2026-11-07 08:20:00', NULL, NULL),
    (6,  '2026-12-07', 'ENFERMERIA', 'PROGRAMADO', NULL,                  NULL, NULL),
    -- 7 · Diego Alejandro, hipertensión (30 días): nunca ha tenido un control realizado
    (7,  '2026-11-26', 'ENFERMERIA', 'PROGRAMADO', NULL,                  NULL, NULL),
    -- 8 · José Luis, diabetes (60 días)
    (8,  '2026-11-22', 'ENFERMERIA', 'REALIZADO',  '2026-11-22 07:40:00', NULL, NULL),
    (8,  '2027-01-21', 'ENFERMERIA', 'PROGRAMADO', NULL,                  NULL, NULL),
    -- 9 · Luz Marina, diabetes (30 días)
    (9,  '2026-11-05', 'MEDICINA',   'REALIZADO',  '2026-11-05 08:20:00', 87,   'Control hecho dentro de la consulta de medicina interna'),
    (9,  '2026-12-05', 'ENFERMERIA', 'PROGRAMADO', NULL,                  NULL, NULL),
    -- 10 · Paula Andrea, diabetes (90 días): al día, primer control en enero
    (10, '2027-01-07', 'ENFERMERIA', 'PROGRAMADO', NULL,                  NULL, NULL),
    -- 11 · Hernando, diabetes (30 días)
    (11, '2026-10-24', 'ENFERMERIA', 'REALIZADO',  '2026-10-24 08:10:00', NULL, NULL),
    (11, '2026-11-23', 'ENFERMERIA', 'REALIZADO',  '2026-11-23 08:05:00', NULL, NULL),
    (11, '2026-12-23', 'ENFERMERIA', 'PROGRAMADO', NULL,                  NULL, NULL),
    -- 12 · Natalia Cristina, diabetes (30 días): atrasada con controles
    (12, '2026-10-23', 'ENFERMERIA', 'REALIZADO',  '2026-10-23 09:30:00', NULL, NULL),
    (12, '2026-11-22', 'ENFERMERIA', 'INCUMPLIDO', NULL,                  NULL, 'No asistió'),
    (12, '2026-12-10', 'ENFERMERIA', 'PROGRAMADO', NULL,                  NULL, NULL);

-- ---------------------------------------------------------------------
-- 2.5 Mediciones (40), solo en controles REALIZADOS.
-- Casos de borde a propósito:
--   · Control 2: diastólica 89 = máximo -> EN meta (los límites cuentan).
--   · Control 12: glucosa 104 en un hipertenso -> sin meta en HIPERTENSION:
--     se guarda pero no es fuera de meta.
--   · Control 28: IMC 18.1 < mínimo 18.5 -> fuera de meta por debajo.
-- ---------------------------------------------------------------------
INSERT INTO control_measurements (control_id, indicator, measured_value) VALUES
    (1,  'PRESION_SISTOLICA', 154), (1,  'PRESION_DIASTOLICA', 92), (1,  'IMC', 36.2),
    (2,  'PRESION_SISTOLICA', 149), (2,  'PRESION_DIASTOLICA', 89), (2,  'COLESTEROL_LDL', 141),
    (4,  'PRESION_SISTOLICA', 146), (4,  'PRESION_DIASTOLICA', 88),
    (6,  'PRESION_SISTOLICA', 150), (6,  'PRESION_DIASTOLICA', 94), (6,  'IMC', 28.1),
    (8,  'PRESION_SISTOLICA', 138), (8,  'PRESION_DIASTOLICA', 84),
    (12, 'PRESION_SISTOLICA', 142), (12, 'PRESION_DIASTOLICA', 86), (12, 'IMC', 29.1), (12, 'GLUCOSA_AYUNAS', 104),
    (14, 'PRESION_SISTOLICA', 127), (14, 'PRESION_DIASTOLICA', 76), (14, 'IMC', 32.3),
    (16, 'PRESION_SISTOLICA', 165), (16, 'PRESION_DIASTOLICA', 90),
    (17, 'PRESION_SISTOLICA', 168), (17, 'PRESION_DIASTOLICA', 91), (17, 'COLESTEROL_LDL', 150),
    (20, 'GLUCOSA_AYUNAS', 168), (20, 'HBA1C', 7.8), (20, 'COLESTEROL_LDL', 112),
    (22, 'GLUCOSA_AYUNAS', 118), (22, 'HBA1C', 6.5), (22, 'IMC', 30.7),
    (25, 'GLUCOSA_AYUNAS', 152), (25, 'HBA1C', 7.4),
    (26, 'GLUCOSA_AYUNAS', 145), (26, 'HBA1C', 7.2), (26, 'PRESION_SISTOLICA', 160), (26, 'PRESION_DIASTOLICA', 88),
    (28, 'GLUCOSA_AYUNAS', 96),  (28, 'HBA1C', 6.2), (28, 'IMC', 18.1);

-- ---------------------------------------------------------------------
-- 2.6 Alertas semilla. El trigger todavía no existe, así que las
-- FUERA_DE_META se crean aquí con la MISMA regla y el MISMO formato de
-- detalle que usará el trigger: una por cada medición fuera de la meta
-- de su programa, con la fecha y hora del control.
-- ---------------------------------------------------------------------
INSERT INTO program_alerts (alert_type, measurement_id, generated_at, detail)
SELECT 'FUERA_DE_META', cm.id, pc.performed_at,
       CONCAT(cm.indicator, ': valor ', cm.measured_value, ' fuera de la meta de ', pe.program,
              ' (mín ', IFNULL(pg.min_value, '—'), ', máx ', IFNULL(pg.max_value, '—'), ')')
FROM control_measurements cm
JOIN program_controls pc    ON pc.id = cm.control_id
JOIN program_enrollments pe ON pe.id = pc.enrollment_id
JOIN program_goals pg       ON pg.program = pe.program AND pg.indicator = cm.indicator
WHERE (pg.min_value IS NOT NULL AND cm.measured_value < pg.min_value)
   OR (pg.max_value IS NOT NULL AND cm.measured_value > pg.max_value)
ORDER BY cm.id;

-- Dos SIN_CONTROL que ya había generado la revisión diaria:
--   Gloria (3): el 13-nov llevaba 31 días desde su control del 13-oct.
--   Natalia (12): el 24-nov llevaba 32 días desde su control del 23-oct.
INSERT INTO program_alerts (alert_type, enrollment_id, generated_at, detail) VALUES
    ('SIN_CONTROL', 3,  '2026-11-13 06:00:00', 'Lleva 31 días sin control; su intervalo es de 30 días.'),
    ('SIN_CONTROL', 12, '2026-11-24 06:00:00', 'Lleva 32 días sin control; su intervalo es de 30 días.');

-- Coherencia: cada medición fuera de meta tiene exactamente una alerta.
SELECT COUNT(*) AS mediciones_fuera_de_meta_sin_alerta
FROM control_measurements cm
JOIN program_controls pc    ON pc.id = cm.control_id
JOIN program_enrollments pe ON pe.id = pc.enrollment_id
JOIN program_goals pg       ON pg.program = pe.program AND pg.indicator = cm.indicator
WHERE (cm.measured_value < pg.min_value OR cm.measured_value > pg.max_value)
  AND NOT EXISTS (SELECT 1 FROM program_alerts al WHERE al.measurement_id = cm.id);
-- Resultado esperado: 0

-- ---------------------------------------------------------------------
-- 2.7 UPDATE con su SELECT previo: Luz Dary gestiona alertas.
-- ---------------------------------------------------------------------
-- a) La SIN_CONTROL de Gloria: la llamó y le reprogramó el control.
SELECT id, alert_type, enrollment_id, generated_at, status, managed_at, management_note
FROM program_alerts
WHERE alert_type = 'SIN_CONTROL' AND enrollment_id = 3;

UPDATE program_alerts
SET status = 'GESTIONADA',
    managed_at = '2026-11-13 10:20:00',
    management_note = 'Se llamó a la paciente; control reprogramado para el 30 de noviembre'
WHERE alert_type = 'SIN_CONTROL' AND enrollment_id = 3 AND status = 'ABIERTA';

SELECT id, alert_type, enrollment_id, generated_at, status, managed_at, management_note
FROM program_alerts
WHERE alert_type = 'SIN_CONTROL' AND enrollment_id = 3;

-- b) Las FUERA_DE_META de octubre se revisaron en el comité del 3 de noviembre.
SELECT id, generated_at, detail, status
FROM program_alerts
WHERE alert_type = 'FUERA_DE_META' AND generated_at < '2026-11-01'
ORDER BY generated_at, id;

UPDATE program_alerts
SET status = 'GESTIONADA',
    managed_at = '2026-11-03 14:00:00',
    management_note = 'Revisada en el comité de noviembre; se llamó al paciente'
WHERE alert_type = 'FUERA_DE_META' AND status = 'ABIERTA' AND generated_at < '2026-11-01';

SELECT status, COUNT(*) AS alertas FROM program_alerts GROUP BY status ORDER BY status;

-- ---------------------------------------------------------------------
-- 2.8 Conteo: mínimo 10 registros en cada tabla nueva.
-- ---------------------------------------------------------------------
SELECT 'program_goals' AS tabla, COUNT(*) AS registros FROM program_goals
UNION ALL SELECT 'program_enrollments',  COUNT(*) FROM program_enrollments
UNION ALL SELECT 'program_controls',     COUNT(*) FROM program_controls
UNION ALL SELECT 'control_measurements', COUNT(*) FROM control_measurements
UNION ALL SELECT 'program_alerts',       COUNT(*) FROM program_alerts;

-- ---------------------------------------------------------------------
-- 2.9 Errores provocados: lo que la ESTRUCTURA debe rechazar.
-- ---------------------------------------------------------------------
-- RC-03 · ⚠️ ESPERADO: ERROR 1062 Duplicate entry '1-HIPERTENSION' for key 'program_enrollments.patient_id'
INSERT INTO program_enrollments (patient_id, program, doctor_id, enrollment_date, control_interval_days)
VALUES (1, 'HIPERTENSION', 1, '2026-11-30', 30);

-- RC-04 · ⚠️ ESPERADO: ERROR 3819 Check constraint 'program_enrollments_chk_1' is violated. (intervalo de 45 días)
INSERT INTO program_enrollments (patient_id, program, doctor_id, enrollment_date, control_interval_days)
VALUES (23, 'HIPERTENSION', 1, '2026-11-30', 45);

-- RC-01 · ⚠️ ESPERADO: ERROR 1265 Data truncated for column 'program' at row 1 (programa que no existe en el ENUM)
INSERT INTO program_enrollments (patient_id, program, doctor_id, enrollment_date, control_interval_days)
VALUES (23, 'ASMA', 1, '2026-11-30', 30);

-- RC-05 · ⚠️ ESPERADO: ERROR 3819 Check constraint 'program_enrollments_chk_3' is violated. (EGRESADA sin motivo)
INSERT INTO program_enrollments (patient_id, program, doctor_id, enrollment_date, control_interval_days,
                                 status, discharge_date)
VALUES (23, 'HIPERTENSION', 1, '2026-10-05', 30, 'EGRESADA', '2026-11-30');

-- RC-05 · ⚠️ ESPERADO: ERROR 3819 Check constraint 'program_enrollments_chk_2' is violated. (EGRESADA sin fecha)
UPDATE program_enrollments SET status = 'EGRESADA', discharge_reason = 'TRASLADO' WHERE id = 1;

-- RC-05 · ⚠️ ESPERADO: ERROR 3819 Check constraint 'program_enrollments_chk_4' is violated. (egreso antes de la inscripción)
UPDATE program_enrollments SET status = 'EGRESADA', discharge_date = '2026-09-01', discharge_reason = 'TRASLADO' WHERE id = 1;

-- RC-06 · ⚠️ ESPERADO: ERROR 1062 Duplicate entry 'HIPERTENSION-IMC' for key 'program_goals.program' (segunda meta del mismo indicador)
INSERT INTO program_goals (program, indicator, min_value, max_value) VALUES ('HIPERTENSION', 'IMC', 18, 25);

-- RC-06 · ⚠️ ESPERADO: ERROR 3819 Check constraint 'program_goals_chk_3' is violated. (meta sin límites)
UPDATE program_goals SET min_value = NULL, max_value = NULL WHERE program = 'DIABETES' AND indicator = 'HBA1C';

-- RC-06 · ⚠️ ESPERADO: ERROR 3819 Check constraint 'program_goals_chk_4' is violated. (máximo menor que el mínimo)
UPDATE program_goals SET min_value = 130, max_value = 80 WHERE program = 'DIABETES' AND indicator = 'GLUCOSA_AYUNAS';

-- RC-07 · ⚠️ ESPERADO: ERROR 3819 Check constraint 'program_controls_chk_1' is violated. (REALIZADO sin fecha de realización)
UPDATE program_controls SET status = 'REALIZADO' WHERE id = 3;

-- RC-07 · ⚠️ ESPERADO: ERROR 3819 Check constraint 'program_controls_chk_1' is violated. (PROGRAMADO con fecha de realización)
INSERT INTO program_controls (enrollment_id, scheduled_date, control_type, status, performed_at)
VALUES (10, '2026-12-15', 'ENFERMERIA', 'PROGRAMADO', '2026-12-15 08:00:00');

-- RC-08 · ⚠️ ESPERADO: ERROR 1062 Duplicate entry '1-2026-12-28' for key 'program_controls.enrollment_id' (dos controles el mismo día)
INSERT INTO program_controls (enrollment_id, scheduled_date, control_type) VALUES (1, '2026-12-28', 'ENFERMERIA');

-- RC-08 · ⚠️ ESPERADO: ERROR 1062 Duplicate entry '114' for key 'program_controls.encounter_id' (una atención para dos controles)
INSERT INTO program_controls (enrollment_id, scheduled_date, control_type, status, performed_at, encounter_id)
VALUES (1, '2026-11-29', 'MEDICINA', 'REALIZADO', '2026-11-29 09:00:00', 114);

-- RC-09 · ⚠️ ESPERADO: ERROR 1062 Duplicate entry '1-PRESION_SISTOLICA' for key 'control_measurements.control_id' (indicador repetido)
INSERT INTO control_measurements (control_id, indicator, measured_value) VALUES (1, 'PRESION_SISTOLICA', 150);

-- RC-09 · ⚠️ ESPERADO: ERROR 3819 Check constraint 'control_measurements_chk_1' is violated. (valor 0)
INSERT INTO control_measurements (control_id, indicator, measured_value) VALUES (4, 'IMC', 0);

-- RC-09 · ⚠️ ESPERADO: ERROR 3819 Check constraint 'control_measurements_chk_1' is violated. (valor negativo)
INSERT INTO control_measurements (control_id, indicator, measured_value) VALUES (4, 'IMC', -27.5);

-- RC-12 · ⚠️ ESPERADO: ERROR 3819 Check constraint 'program_alerts_chk_1' is violated. (FUERA_DE_META sin medición)
INSERT INTO program_alerts (alert_type, generated_at, detail)
VALUES ('FUERA_DE_META', '2026-11-30 08:00:00', 'Alerta sin medición');

-- RC-12 · ⚠️ ESPERADO: ERROR 3819 Check constraint 'program_alerts_chk_3' is violated. (GESTIONADA sin fecha de gestión)
UPDATE program_alerts SET status = 'GESTIONADA' WHERE alert_type = 'SIN_CONTROL' AND enrollment_id = 12;


/* =====================================================================
   3. DQL
   ===================================================================== */

-- ---------------------------------------------------------------------
-- Consulta 1 · ¿A quién hay que llamar en diciembre?
-- Negocio: controles de diciembre de 2026 que siguen PROGRAMADO, con el
--   teléfono principal para confirmar.
-- Técnica: JOIN de controles -> inscripción -> paciente y médico, y
--   LEFT JOIN al teléfono principal (is_primary) para que el control salga
--   aunque el paciente no tenga teléfono principal (queda NULL).
-- ---------------------------------------------------------------------
SELECT pc.scheduled_date                       AS fecha_control,
       CONCAT(p.first_name, ' ', p.last_name)  AS paciente,
       pp.phone_number                         AS telefono_principal,
       pe.program                              AS programa,
       pc.control_type                         AS tipo_control,
       CONCAT(d.first_name, ' ', d.last_name)  AS medico_tratante
FROM program_controls pc
JOIN program_enrollments pe ON pe.id = pc.enrollment_id
JOIN patients p             ON p.id = pe.patient_id
JOIN doctors d              ON d.id = pe.doctor_id
LEFT JOIN patient_phones pp ON pp.patient_id = p.id AND pp.is_primary = TRUE
WHERE pc.status = 'PROGRAMADO'
  AND pc.scheduled_date BETWEEN '2026-12-01' AND '2026-12-31'
ORDER BY fecha_control, paciente;

-- ---------------------------------------------------------------------
-- Consulta 2 · ¿Qué mediciones de noviembre se salieron de la meta?
-- Negocio: mediciones de controles REALIZADOS en noviembre de 2026 fuera
--   de la meta de su programa, para el comité.
-- Técnica: JOIN con program_goals por (programa, indicador). Es INNER: un
--   indicador sin meta en ese programa no tiene fila y no sale. Las metas
--   de un solo límite tienen el otro en NULL: "valor < NULL" da NULL (no
--   verdadero), así que solo cuenta el límite que existe. Los límites son
--   inclusivos: fuera = menor que el mínimo o mayor que el máximo.
-- Orden: el indicador es un ENUM y ordena por su posición en el ENUM.
-- ---------------------------------------------------------------------
SELECT DATE(pc.performed_at)                  AS fecha,
       CONCAT(p.first_name, ' ', p.last_name) AS paciente,
       pe.program                             AS programa,
       cm.indicator                           AS indicador,
       cm.measured_value                      AS valor,
       pg.min_value                           AS meta_minima,
       pg.max_value                           AS meta_maxima
FROM control_measurements cm
JOIN program_controls pc    ON pc.id = cm.control_id
JOIN program_enrollments pe ON pe.id = pc.enrollment_id
JOIN patients p             ON p.id = pe.patient_id
JOIN program_goals pg       ON pg.program = pe.program AND pg.indicator = cm.indicator
WHERE pc.status = 'REALIZADO'
  AND pc.performed_at >= '2026-11-01' AND pc.performed_at < '2026-12-01'
  AND (cm.measured_value < pg.min_value OR cm.measured_value > pg.max_value)
ORDER BY fecha, paciente, indicador;

-- ---------------------------------------------------------------------
-- Consulta 3 · ¿Qué médicos tratantes tienen pacientes que no cumplen?
-- Negocio: por médico tratante, controles cuya fecha programada ya llegó
--   (hasta el corte, incluido), sin los cancelados: debidos, realizados,
--   no realizados (INCUMPLIDO + PROGRAMADO vencido) y % de cumplimiento.
-- Técnica: agregación condicional. En MySQL una comparación vale 1 o 0,
--   así que SUM(condición) cuenta las filas que la cumplen.
-- ---------------------------------------------------------------------
SELECT CONCAT(d.first_name, ' ', d.last_name)                         AS medico_tratante,
       COUNT(*)                                                       AS controles_debidos,
       SUM(pc.status = 'REALIZADO')                                   AS realizados,
       SUM(pc.status IN ('INCUMPLIDO', 'PROGRAMADO'))                 AS no_realizados,
       ROUND(100 * SUM(pc.status = 'REALIZADO') / COUNT(*), 2)        AS porcentaje_cumplimiento
FROM program_controls pc
JOIN program_enrollments pe ON pe.id = pc.enrollment_id
JOIN doctors d              ON d.id = pe.doctor_id
WHERE pc.scheduled_date <= '2026-11-30'
  AND pc.status <> 'CANCELADO'
GROUP BY d.id, d.first_name, d.last_name
ORDER BY porcentaje_cumplimiento, medico_tratante;

-- ---------------------------------------------------------------------
-- Consulta 4 · ¿A quién falta inscribir?
-- Negocio: pacientes con I10 o E11 confirmado en alguna atención que nunca
--   entraron al programa que les corresponde (una EGRESADA cuenta como ya
--   inscrito). Si le faltan los dos programas, sale dos veces.
-- Técnica: CTE "programas" con el mapa programa -> código CIE-10 (así cada
--   diagnóstico se convierte en un programa sugerido) y NOT EXISTS
--   correlacionado contra program_enrollments, sin filtrar por estado.
--   MAX(fecha) da la atención más reciente con ese diagnóstico.
-- ---------------------------------------------------------------------
WITH programas AS (
    SELECT 'HIPERTENSION' AS programa, 'I10' AS codigo
    UNION ALL
    SELECT 'DIABETES', 'E11'
)
SELECT CONCAT(dt.code, ' ', p.document_number)  AS documento,
       CONCAT(p.first_name, ' ', p.last_name)   AS paciente,
       pr.programa                              AS programa_sugerido,
       MAX(DATE(e.started_at))                  AS ultimo_diagnostico
FROM programas pr
JOIN cie10_codes c          ON c.code = pr.codigo
JOIN encounter_diagnoses ed ON ed.cie10_id = c.id
JOIN encounters e           ON e.id = ed.encounter_id
JOIN appointments a         ON a.id = e.appointment_id
JOIN patients p             ON p.id = a.patient_id
JOIN document_types dt      ON dt.id = p.document_type_id
WHERE NOT EXISTS (SELECT 1
                  FROM program_enrollments pe
                  WHERE pe.patient_id = p.id
                    AND pe.program = pr.programa)
GROUP BY p.id, dt.code, p.document_number, p.first_name, p.last_name, pr.programa
ORDER BY paciente, programa_sugerido;

-- ---------------------------------------------------------------------
-- Consulta 5 · ¿Quién está atrasado?
-- Negocio: inscripciones ACTIVAS cuyos días sin control (desde el último
--   control realizado o, si no tiene, desde la inscripción) superan su
--   intervalo, con los días de atraso.
-- Técnica: subconsulta en el FROM (tabla derivada "uc") con el último
--   control realizado por inscripción, unida con LEFT JOIN para no perder
--   a quien nunca ha tenido uno (COALESCE con la fecha de inscripción).
--   Todo va dentro de otra tabla derivada "t" para poder filtrar y restar
--   con los alias calculados.
-- ---------------------------------------------------------------------
SELECT t.paciente, t.programa, t.intervalo_dias, t.ultimo_control,
       t.dias_sin_control,
       t.dias_sin_control - t.intervalo_dias AS dias_de_atraso
FROM (
    SELECT CONCAT(p.first_name, ' ', p.last_name) AS paciente,
           pe.program                             AS programa,
           pe.control_interval_days               AS intervalo_dias,
           uc.ultimo_control,
           DATEDIFF('2026-11-30', COALESCE(uc.ultimo_control, pe.enrollment_date)) AS dias_sin_control
    FROM program_enrollments pe
    JOIN patients p ON p.id = pe.patient_id
    LEFT JOIN (SELECT enrollment_id, MAX(DATE(performed_at)) AS ultimo_control
               FROM program_controls
               WHERE status = 'REALIZADO' AND performed_at < '2026-12-01'
               GROUP BY enrollment_id) AS uc ON uc.enrollment_id = pe.id
    WHERE pe.status = 'ACTIVA'
) AS t
WHERE t.dias_sin_control > t.intervalo_dias
ORDER BY dias_de_atraso DESC, t.paciente;

-- ---------------------------------------------------------------------
-- Consulta 6 ⭐ · ¿Cuál es la última presión de cada hipertenso?
-- Negocio: para cada inscrito ACTIVO en hipertensión, la sistólica más
--   reciente hasta el corte, venga de un control del programa (de
--   cualquiera de sus programas) o de los signos vitales de una consulta.
-- Técnica: CTE "tomas" que une (UNION ALL) las dos fuentes con una columna
--   "origen"; CTE "ranking" con ROW_NUMBER() por paciente, de la más
--   reciente a la más vieja, y se toma la 1. LEFT JOIN para que un inscrito
--   sin ninguna toma también aparezca (estado SIN_TOMA). La meta sale de
--   program_goals (HIPERTENSION, PRESION_SISTOLICA).
-- ---------------------------------------------------------------------
WITH tomas AS (
    SELECT pe.patient_id, pc.performed_at AS toma, 'PROGRAMA' AS origen, cm.measured_value AS sistolica
    FROM control_measurements cm
    JOIN program_controls pc    ON pc.id = cm.control_id
    JOIN program_enrollments pe ON pe.id = pc.enrollment_id
    WHERE cm.indicator = 'PRESION_SISTOLICA'
      AND pc.status = 'REALIZADO'
      AND pc.performed_at < '2026-12-01'
    UNION ALL
    SELECT a.patient_id, vs.taken_at, 'CONSULTA', vs.systolic_bp
    FROM vital_signs vs
    JOIN encounters e   ON e.id = vs.encounter_id
    JOIN appointments a ON a.id = e.appointment_id
    WHERE vs.taken_at < '2026-12-01'
),
ranking AS (
    SELECT t.*, ROW_NUMBER() OVER (PARTITION BY t.patient_id ORDER BY t.toma DESC, t.origen DESC) AS rn
    FROM tomas t
)
SELECT CONCAT(p.first_name, ' ', p.last_name) AS paciente,
       r.toma                                 AS ultima_toma,
       r.origen,
       r.sistolica,
       pg.max_value                           AS meta_maxima,
       CASE
           WHEN r.sistolica IS NULL THEN 'SIN_TOMA'
           WHEN r.sistolica > pg.max_value
             OR r.sistolica < pg.min_value THEN 'FUERA_DE_META'
           ELSE 'EN_META'
       END                                    AS estado
FROM program_enrollments pe
JOIN patients p       ON p.id = pe.patient_id
JOIN program_goals pg ON pg.program = 'HIPERTENSION' AND pg.indicator = 'PRESION_SISTOLICA'
LEFT JOIN ranking r   ON r.patient_id = pe.patient_id AND r.rn = 1
WHERE pe.program = 'HIPERTENSION'
  AND pe.status = 'ACTIVA'
ORDER BY CASE WHEN r.sistolica > pg.max_value OR r.sistolica < pg.min_value THEN 0 ELSE 1 END,
         r.sistolica DESC,
         paciente;


/* =====================================================================
   4. DQL avanzado
   Dentro de los objetos se usa la fecha recibida o la fecha de corte
   2026-11-30, nunca CURDATE() ni NOW().
   ===================================================================== */

-- ---------------------------------------------------------------------
-- 8.1 Función · fn_dias_sin_control(p_inscripcion, p_fecha)
-- Días entre el último control REALIZADO de la inscripción hasta p_fecha
-- (los posteriores no cuentan) y p_fecha. Sin controles realizados, desde
-- la inscripción. Inscripción inexistente (o fecha NULL) -> NULL.
-- NOT DETERMINISTIC READS SQL DATA: lee program_enrollments y
-- program_controls, que cambian cada vez que se realiza un control.
-- ---------------------------------------------------------------------
DROP FUNCTION IF EXISTS fn_dias_sin_control;
DELIMITER $$
CREATE FUNCTION fn_dias_sin_control(p_inscripcion BIGINT, p_fecha DATE)
RETURNS INT
NOT DETERMINISTIC
READS SQL DATA
BEGIN
    DECLARE v_fecha_inscripcion DATE;
    DECLARE v_ultimo_control DATE;

    SET v_fecha_inscripcion = (SELECT enrollment_date
                               FROM program_enrollments
                               WHERE id = p_inscripcion);

    IF v_fecha_inscripcion IS NULL OR p_fecha IS NULL THEN
        RETURN NULL;
    END IF;

    SET v_ultimo_control = (SELECT MAX(DATE(performed_at))
                            FROM program_controls
                            WHERE enrollment_id = p_inscripcion
                              AND status = 'REALIZADO'
                              AND performed_at < p_fecha + INTERVAL 1 DAY);

    RETURN DATEDIFF(p_fecha, COALESCE(v_ultimo_control, v_fecha_inscripcion));
END$$
DELIMITER ;

-- Inscrito atrasado: Gloria (3), último control 2026-10-13 -> 48 (intervalo 30).
SELECT fn_dias_sin_control(3, '2026-11-30') AS gloria_atrasada;
-- Nunca ha tenido controles realizados: Diego (7), inscrito 2026-10-27 -> 34.
SELECT fn_dias_sin_control(7, '2026-11-30') AS diego_sin_controles;
-- Al día: Rosa Elena (1), último control 2026-11-27 -> 3.
SELECT fn_dias_sin_control(1, '2026-11-30') AS rosa_al_dia;
-- Fecha anterior a su último control: Hernando HTA (6) tiene controles el
-- 2026-10-08 y el 2026-11-07; al 2026-11-01 el de noviembre no cuenta -> 24.
SELECT fn_dias_sin_control(6, '2026-11-01') AS hernando_al_1_nov;
-- Inscripción inexistente -> NULL.
SELECT fn_dias_sin_control(999, '2026-11-30') AS inexistente;
-- Uso sobre la tabla: días sin control de cada inscripción activa al corte.
SELECT pe.id, CONCAT(p.first_name, ' ', p.last_name) AS paciente, pe.program,
       pe.control_interval_days AS intervalo, fn_dias_sin_control(pe.id, '2026-11-30') AS dias_sin_control
FROM program_enrollments pe
JOIN patients p ON p.id = pe.patient_id
WHERE pe.status = 'ACTIVA'
ORDER BY dias_sin_control DESC, pe.id;

-- ---------------------------------------------------------------------
-- 8.2 Procedimiento · sp_inscribir_paciente_cronico
-- Inscribe y programa el primer control de ENFERMERIA (fecha + intervalo)
-- en una sola transacción. Valida, cada cosa con su mensaje:
--   1 programa · 2 intervalo · 3 paciente existe y activo · 4 médico activo
--   5 diagnóstico confirmado en una atención de esa fecha o anterior
--   6 que no esté ya inscrito en ese programa.
-- "Paciente activo": patients no tiene columna de estado y 01 no se puede
-- modificar; se considera inactivo al paciente con un egreso por
-- FALLECIMIENTO en cualquier programa.
-- Si un INSERT falla, el EXIT HANDLER hace ROLLBACK: no queda nada.
-- ---------------------------------------------------------------------
DROP PROCEDURE IF EXISTS sp_inscribir_paciente_cronico;
DELIMITER $$
CREATE PROCEDURE sp_inscribir_paciente_cronico(
    IN  p_paciente        BIGINT,
    IN  p_programa        VARCHAR(20),
    IN  p_medico          BIGINT,
    IN  p_fecha           DATE,
    IN  p_intervalo_dias  INT,
    OUT p_inscripcion_id  BIGINT
)
BEGIN
    DECLARE v_codigo VARCHAR(10);
    DECLARE v_mensaje VARCHAR(255);

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        SET p_inscripcion_id = NULL;
        RESIGNAL;
    END;

    SET p_inscripcion_id = NULL;

    -- 1. El programa existe (y su código CIE-10).
    SET v_codigo = CASE p_programa WHEN 'HIPERTENSION' THEN 'I10'
                                   WHEN 'DIABETES'     THEN 'E11' END;
    IF v_codigo IS NULL THEN
        SET v_mensaje = CONCAT('El programa "', IFNULL(p_programa, 'NULL'),
                               '" no existe: los programas son HIPERTENSION y DIABETES.');
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = v_mensaje;
    END IF;

    -- 2. Intervalo de 30, 60 o 90 días.
    IF p_intervalo_dias IS NULL OR p_intervalo_dias NOT IN (30, 60, 90) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El intervalo de control debe ser de 30, 60 o 90 días.';
    END IF;

    -- 3. El paciente existe y está activo.
    IF NOT EXISTS (SELECT 1 FROM patients WHERE id = p_paciente) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El paciente no existe.';
    END IF;
    IF EXISTS (SELECT 1 FROM program_enrollments
               WHERE patient_id = p_paciente AND discharge_reason = 'FALLECIMIENTO') THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El paciente no está activo: tiene un egreso por fallecimiento.';
    END IF;

    -- 4. El médico tratante existe y está activo.
    IF NOT EXISTS (SELECT 1 FROM doctors WHERE id = p_medico AND is_active = TRUE) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El médico tratante no existe o está inactivo.';
    END IF;

    -- 5. Diagnóstico del programa confirmado en una atención de esa fecha o anterior.
    IF p_fecha IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'La fecha de inscripción es obligatoria.';
    END IF;
    IF NOT EXISTS (SELECT 1
                   FROM encounter_diagnoses ed
                   JOIN cie10_codes c  ON c.id = ed.cie10_id
                   JOIN encounters e   ON e.id = ed.encounter_id
                   JOIN appointments a ON a.id = e.appointment_id
                   WHERE a.patient_id = p_paciente
                     AND c.code = v_codigo
                     AND e.started_at < p_fecha + INTERVAL 1 DAY) THEN
        SET v_mensaje = CONCAT('El paciente no tiene el diagnóstico ', v_codigo,
                               ' confirmado en una atención del ', p_fecha, ' o anterior.');
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = v_mensaje;
    END IF;

    -- 6. No está ya inscrito (ACTIVA o EGRESADA) en ese programa.
    IF EXISTS (SELECT 1 FROM program_enrollments
               WHERE patient_id = p_paciente AND program = p_programa) THEN
        SET v_mensaje = CONCAT('El paciente ya está inscrito en el programa ', p_programa, '.');
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = v_mensaje;
    END IF;

    -- Todo o nada: inscripción + primer control de enfermería.
    START TRANSACTION;

    INSERT INTO program_enrollments (patient_id, program, doctor_id, enrollment_date, control_interval_days)
    VALUES (p_paciente, p_programa, p_medico, p_fecha, p_intervalo_dias);

    SET p_inscripcion_id = LAST_INSERT_ID();

    INSERT INTO program_controls (enrollment_id, scheduled_date, control_type, status, notes)
    VALUES (p_inscripcion_id, p_fecha + INTERVAL p_intervalo_dias DAY, 'ENFERMERIA', 'PROGRAMADO',
            'Primer control, programado al inscribir');

    COMMIT;
END$$
DELIMITER ;

-- Prueba que funciona: Gabriel Rojas (23) tiene I10 desde el 2026-10-05.
-- Se inscribe en HIPERTENSION el 2026-11-30 con la Dra. Salazar, cada 60 días.
CALL sp_inscribir_paciente_cronico(23, 'HIPERTENSION', 1, '2026-11-30', 60, @insc_gabriel);
SELECT @insc_gabriel AS inscripcion_creada;   -- 14 (el 13 lo consumió un INSERT fallido de 2.9: InnoDB no reutiliza ids)
SELECT id, patient_id, program, doctor_id, enrollment_date, control_interval_days, status
FROM program_enrollments WHERE id = @insc_gabriel;
-- Su primer control: ENFERMERIA, PROGRAMADO, 2026-11-30 + 60 días = 2027-01-29.
SELECT id, enrollment_id, scheduled_date, control_type, status, notes
FROM program_controls WHERE enrollment_id = @insc_gabriel;

-- Conteo antes de las pruebas que fallan (deben quedar iguales: todo o nada).
SELECT (SELECT COUNT(*) FROM program_enrollments) AS inscripciones,
       (SELECT COUNT(*) FROM program_controls)    AS controles;

-- 1 · ⚠️ ESPERADO: ERROR 1644 El programa "ASMA" no existe: los programas son HIPERTENSION y DIABETES.
CALL sp_inscribir_paciente_cronico(23, 'ASMA', 1, '2026-11-30', 30, @falla);
-- 2 · ⚠️ ESPERADO: ERROR 1644 El intervalo de control debe ser de 30, 60 o 90 días.
CALL sp_inscribir_paciente_cronico(23, 'DIABETES', 1, '2026-11-30', 45, @falla);
-- 3 · ⚠️ ESPERADO: ERROR 1644 El paciente no existe.
CALL sp_inscribir_paciente_cronico(999, 'DIABETES', 1, '2026-11-30', 30, @falla);
-- 3 · Paciente inactivo. Nadie ha fallecido en los datos, así que se simula
-- dentro de una transacción que se deshace: el egreso de Carmen (5) pasa a
-- FALLECIMIENTO, se intenta inscribirla y se hace ROLLBACK.
START TRANSACTION;
UPDATE program_enrollments SET discharge_reason = 'FALLECIMIENTO' WHERE id = 5;
-- ⚠️ ESPERADO: ERROR 1644 El paciente no está activo: tiene un egreso por fallecimiento.
CALL sp_inscribir_paciente_cronico(15, 'DIABETES', 10, '2026-11-30', 30, @falla);
ROLLBACK;
SELECT id, status, discharge_date, discharge_reason FROM program_enrollments WHERE id = 5;  -- sigue DECISION_PROPIA
-- 4 · ⚠️ ESPERADO: ERROR 1644 El médico tratante no existe o está inactivo. (Dr. León, 11, inactivo)
CALL sp_inscribir_paciente_cronico(23, 'DIABETES', 11, '2026-11-30', 30, @falla);
-- 5 · ⚠️ ESPERADO: ERROR 1644 El paciente no tiene el diagnóstico E11 confirmado en una atención del 2026-11-30 o anterior. (María Fernanda, 3, no es diabética)
CALL sp_inscribir_paciente_cronico(3, 'DIABETES', 10, '2026-11-30', 30, @falla);
-- 5 · ⚠️ ESPERADO: ERROR 1644 El paciente no tiene el diagnóstico E11 confirmado en una atención del 2026-10-01 o anterior. (Gabriel tiene E11 desde el 2026-10-08: diagnóstico POSTERIOR)
CALL sp_inscribir_paciente_cronico(23, 'DIABETES', 10, '2026-10-01', 30, @falla);
-- 6 · ⚠️ ESPERADO: ERROR 1644 El paciente ya está inscrito en el programa HIPERTENSION. (Rosa Elena, activa)
CALL sp_inscribir_paciente_cronico(1, 'HIPERTENSION', 7, '2026-11-30', 30, @falla);
-- 6 · ⚠️ ESPERADO: ERROR 1644 El paciente ya está inscrito en el programa HIPERTENSION. (Carmen Rosa, EGRESADA también cuenta)
CALL sp_inscribir_paciente_cronico(15, 'HIPERTENSION', 7, '2026-11-30', 30, @falla);

-- Después: mismos conteos. Ninguna llamada fallida dejó inscripción ni control.
SELECT (SELECT COUNT(*) FROM program_enrollments) AS inscripciones,
       (SELECT COUNT(*) FROM program_controls)    AS controles,
       @falla AS id_devuelto_en_fallas;

-- ---------------------------------------------------------------------
-- 8.3 Trigger · trg_control_measurements_after_insert
-- Después de registrar una medición:
--   · si su control no está REALIZADO, la rechaza (el SIGNAL en un AFTER
--     deshace el INSERT de la medición);
--   · si el valor está fuera de la meta del programa de esa inscripción,
--     crea una alerta FUERA_DE_META ABIERTA ligada a la medición, con la
--     fecha y hora del control y un detalle con indicador, valor y meta.
-- Error 1442: un trigger no puede modificar la tabla que lo disparó. Este
-- se dispara en control_measurements y solo ESCRIBE en program_alerts
-- (otra tabla); de program_controls y program_goals solo lee.
-- ---------------------------------------------------------------------
DROP TRIGGER IF EXISTS trg_control_measurements_after_insert;
DELIMITER $$
CREATE TRIGGER trg_control_measurements_after_insert
AFTER INSERT ON control_measurements
FOR EACH ROW
BEGIN
    DECLARE v_estado VARCHAR(20);
    DECLARE v_realizado DATETIME;
    DECLARE v_programa VARCHAR(20);
    DECLARE v_tiene_meta BOOLEAN;
    DECLARE v_min DECIMAL(6,2);
    DECLARE v_max DECIMAL(6,2);
    DECLARE v_mensaje VARCHAR(255);

    SELECT pc.status, pc.performed_at, pe.program
      INTO v_estado, v_realizado, v_programa
    FROM program_controls pc
    JOIN program_enrollments pe ON pe.id = pc.enrollment_id
    WHERE pc.id = NEW.control_id;

    IF v_estado <> 'REALIZADO' THEN
        SET v_mensaje = CONCAT('No se puede registrar la medición: el control ', NEW.control_id,
                               ' está ', v_estado, ' y solo se registran mediciones de controles REALIZADOS.');
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = v_mensaje;
    END IF;

    -- Con agregados siempre hay una fila, aunque el indicador no tenga meta.
    SELECT COUNT(*) > 0, MAX(min_value), MAX(max_value)
      INTO v_tiene_meta, v_min, v_max
    FROM program_goals
    WHERE program = v_programa AND indicator = NEW.indicator;

    IF v_tiene_meta AND ((v_min IS NOT NULL AND NEW.measured_value < v_min)
                      OR (v_max IS NOT NULL AND NEW.measured_value > v_max)) THEN
        INSERT INTO program_alerts (alert_type, measurement_id, generated_at, detail, status)
        VALUES ('FUERA_DE_META', NEW.id, v_realizado,
                CONCAT(NEW.indicator, ': valor ', NEW.measured_value, ' fuera de la meta de ', v_programa,
                       ' (mín ', IFNULL(v_min, '—'), ', máx ', IFNULL(v_max, '—'), ')'),
                'ABIERTA');
    END IF;
END$$
DELIMITER ;

-- Control 10: Gloria (hipertensión), programado para el 2026-11-30.
SELECT id, enrollment_id, scheduled_date, status, performed_at FROM program_controls WHERE id = 10;
SELECT COUNT(*) AS alertas_antes FROM program_alerts;

-- a) Medición en un control PROGRAMADO.
-- ⚠️ ESPERADO: ERROR 1644 No se puede registrar la medición: el control 10 está PROGRAMADO y solo se registran mediciones de controles REALIZADOS.
INSERT INTO control_measurements (control_id, indicator, measured_value) VALUES (10, 'PRESION_SISTOLICA', 146);
SELECT COUNT(*) AS mediciones_del_control_10 FROM control_measurements WHERE control_id = 10;  -- 0

-- b) Gloria vino: el control pasa a REALIZADO.
UPDATE program_controls
SET status = 'REALIZADO', performed_at = '2026-11-30 08:30:00'
WHERE id = 10;
SELECT id, status, performed_at FROM program_controls WHERE id = 10;

-- c) Sistólica 146 > 139: fuera de meta -> genera alerta.
INSERT INTO control_measurements (control_id, indicator, measured_value) VALUES (10, 'PRESION_SISTOLICA', 146);
-- d) Diastólica 84 <= 89: en meta -> no genera alerta.
INSERT INTO control_measurements (control_id, indicator, measured_value) VALUES (10, 'PRESION_DIASTOLICA', 84);
-- e) Glucosa 182: HIPERTENSION no tiene meta de glucosa -> se guarda, sin alerta.
INSERT INTO control_measurements (control_id, indicator, measured_value) VALUES (10, 'GLUCOSA_AYUNAS', 182);

SELECT cm.id, cm.indicator, cm.measured_value, al.id AS alerta, al.generated_at, al.detail, al.status
FROM control_measurements cm
LEFT JOIN program_alerts al ON al.measurement_id = cm.id
WHERE cm.control_id = 10
ORDER BY cm.id;
-- Esperado: solo la sistólica tiene alerta (fecha 2026-11-30 08:30:00).
SELECT COUNT(*) AS alertas_despues FROM program_alerts;   -- una más que antes

-- ---------------------------------------------------------------------
-- 8.4 Evento · evt_alertar_sin_control_diario
-- Todos los días, con la fecha de corte:
--   1. PROGRAMADO con fecha anterior al corte -> INCUMPLIDO;
--   2. una alerta SIN_CONTROL ABIERTA para cada inscripción ACTIVA cuyos
--      días sin control (fn_dias_sin_control) superan su intervalo, salvo
--      que ya tenga una SIN_CONTROL ABIERTA (no se repite).
-- ---------------------------------------------------------------------
SET GLOBAL event_scheduler = ON;

DROP EVENT IF EXISTS evt_alertar_sin_control_diario;
DELIMITER $$
CREATE EVENT evt_alertar_sin_control_diario
ON SCHEDULE EVERY 1 DAY STARTS CURRENT_TIMESTAMP + INTERVAL 2 SECOND
ON COMPLETION PRESERVE
DO
BEGIN
    DECLARE v_corte DATE DEFAULT '2026-11-30';

    UPDATE program_controls
    SET status = 'INCUMPLIDO'
    WHERE status = 'PROGRAMADO'
      AND scheduled_date < v_corte;

    INSERT INTO program_alerts (alert_type, enrollment_id, generated_at, detail, status)
    SELECT 'SIN_CONTROL', pe.id, TIMESTAMP(v_corte, '06:00:00'),
           CONCAT('Lleva ', fn_dias_sin_control(pe.id, v_corte), ' días sin control; su intervalo es de ',
                  pe.control_interval_days, ' días.'),
           'ABIERTA'
    FROM program_enrollments pe
    WHERE pe.status = 'ACTIVA'
      AND fn_dias_sin_control(pe.id, v_corte) > pe.control_interval_days
      AND NOT EXISTS (SELECT 1
                      FROM program_alerts al
                      WHERE al.enrollment_id = pe.id
                        AND al.alert_type = 'SIN_CONTROL'
                        AND al.status = 'ABIERTA');
END$$
DELIMITER ;

-- Antes:
--  · controles PROGRAMADO vencidos: el 19 de Diego (2026-11-26);
--  · atrasadas: Natalia (12, ya tiene SIN_CONTROL ABIERTA -> no se repite)
--    y Diego (7, sin alerta -> se crea). Gloria ya está al día (control 10).
SELECT id, enrollment_id, scheduled_date, status FROM program_controls
WHERE status = 'PROGRAMADO' AND scheduled_date < '2026-11-30';
SELECT id, alert_type, enrollment_id, generated_at, detail, status FROM program_alerts
WHERE alert_type = 'SIN_CONTROL' ORDER BY id;

SELECT SLEEP(4);

-- Después: el control 19 quedó INCUMPLIDO y apareció una SIN_CONTROL para Diego.
SELECT id, enrollment_id, scheduled_date, status FROM program_controls WHERE id = 19;
SELECT id, alert_type, enrollment_id, generated_at, detail, status FROM program_alerts
WHERE alert_type = 'SIN_CONTROL' ORDER BY id;
SELECT COUNT(*) AS alertas_sin_control_tras_1a_ejecucion FROM program_alerts WHERE alert_type = 'SIN_CONTROL';

-- No duplica: se vuelve a disparar y el número de alertas no cambia.
ALTER EVENT evt_alertar_sin_control_diario
ON SCHEDULE EVERY 1 DAY STARTS CURRENT_TIMESTAMP + INTERVAL 2 SECOND
ENABLE;
SELECT SLEEP(4);
SELECT COUNT(*) AS alertas_sin_control_tras_2a_ejecucion FROM program_alerts WHERE alert_type = 'SIN_CONTROL';
SELECT event_name, status, last_executed FROM information_schema.events
WHERE event_schema = 'medicita_ips' AND event_name = 'evt_alertar_sin_control_diario';

-- Apagado del evento de prueba.
ALTER EVENT evt_alertar_sin_control_diario DISABLE;
SELECT event_name, status FROM information_schema.events
WHERE event_schema = 'medicita_ips' AND event_name = 'evt_alertar_sin_control_diario';


/* =====================================================================
   5. DCL
   Rol de enfermería del programa: privilegio mínimo.
   Puede: consultar las 5 tablas; programar controles y actualizar solo
          status, performed_at y notes; registrar mediciones; gestionar
          alertas (solo status, managed_at y management_note); inscribir
          SOLO con el procedimiento; usar la función; ver nombre de
          pacientes y médicos y los teléfonos de los pacientes.
   No puede: borrar nada; cambiar metas; insertar inscripciones directo;
          ver documento, dirección o correo de pacientes; ver facturación
          ni otros datos clínicos.
   ===================================================================== */

DROP USER IF EXISTS 'enfermera_medicita'@'localhost';
DROP ROLE IF EXISTS 'rol_enfermeria_cronicos';

CREATE ROLE 'rol_enfermeria_cronicos';

-- Las 5 tablas del programa: consulta.
GRANT SELECT ON medicita_ips.program_goals        TO 'rol_enfermeria_cronicos';
GRANT SELECT ON medicita_ips.program_enrollments  TO 'rol_enfermeria_cronicos';
GRANT SELECT ON medicita_ips.program_controls     TO 'rol_enfermeria_cronicos';
GRANT SELECT ON medicita_ips.control_measurements TO 'rol_enfermeria_cronicos';
GRANT SELECT ON medicita_ips.program_alerts       TO 'rol_enfermeria_cronicos';

-- Programar controles (por columnas: el estado nace PROGRAMADO por DEFAULT,
-- así no puede crear un control ya REALIZADO) y actualizar solo su estado,
-- su fecha de realización y su nota.
GRANT INSERT (enrollment_id, scheduled_date, control_type, encounter_id, notes),
      UPDATE (status, performed_at, notes)
   ON medicita_ips.program_controls TO 'rol_enfermeria_cronicos';

-- Registrar mediciones (el trigger crea la alerta con los permisos de su DEFINER).
GRANT INSERT (control_id, indicator, measured_value)
   ON medicita_ips.control_measurements TO 'rol_enfermeria_cronicos';

-- Gestionar alertas: solo estado, fecha de gestión y nota.
GRANT UPDATE (status, managed_at, management_note)
   ON medicita_ips.program_alerts TO 'rol_enfermeria_cronicos';

-- Datos de contacto: nombre de pacientes y médicos, teléfonos de pacientes.
GRANT SELECT (id, first_name, last_name) ON medicita_ips.patients TO 'rol_enfermeria_cronicos';
GRANT SELECT (id, patient_id, phone_number, phone_type, is_primary)
   ON medicita_ips.patient_phones TO 'rol_enfermeria_cronicos';
GRANT SELECT (id, first_name, last_name) ON medicita_ips.doctors TO 'rol_enfermeria_cronicos';

-- Inscribir solo con el procedimiento (SQL SECURITY DEFINER) y usar la función.
GRANT EXECUTE ON PROCEDURE medicita_ips.sp_inscribir_paciente_cronico TO 'rol_enfermeria_cronicos';
GRANT EXECUTE ON FUNCTION  medicita_ips.fn_dias_sin_control           TO 'rol_enfermeria_cronicos';

-- Usuario de prueba. Contraseña SOLO de práctica.
CREATE USER 'enfermera_medicita'@'localhost' IDENTIFIED BY 'Enfermeria#2026';
GRANT 'rol_enfermeria_cronicos' TO 'enfermera_medicita'@'localhost';
SET DEFAULT ROLE 'rol_enfermeria_cronicos' TO 'enfermera_medicita'@'localhost';

SHOW GRANTS FOR 'enfermera_medicita'@'localhost' USING 'rol_enfermeria_cronicos';

-- =====================================================================
-- EVIDENCIA 1 · Resultado real de SHOW GRANTS (MySQL 8.0)
-- =====================================================================
-- mysql> SHOW GRANTS FOR 'enfermera_medicita'@'localhost' USING 'rol_enfermeria_cronicos';
--   GRANT USAGE ON *.* TO `enfermera_medicita`@`localhost`
--   GRANT SELECT, INSERT (`control_id`, `indicator`, `measured_value`) ON `medicita_ips`.`control_measurements` TO `enfermera_medicita`@`localhost`
--   GRANT SELECT (`first_name`, `id`, `last_name`) ON `medicita_ips`.`doctors` TO `enfermera_medicita`@`localhost`
--   GRANT SELECT (`id`, `is_primary`, `patient_id`, `phone_number`, `phone_type`) ON `medicita_ips`.`patient_phones` TO `enfermera_medicita`@`localhost`
--   GRANT SELECT (`first_name`, `id`, `last_name`) ON `medicita_ips`.`patients` TO `enfermera_medicita`@`localhost`
--   GRANT SELECT, UPDATE (`managed_at`, `management_note`, `status`) ON `medicita_ips`.`program_alerts` TO `enfermera_medicita`@`localhost`
--   GRANT SELECT, INSERT (`control_type`, `encounter_id`, `enrollment_id`, `notes`, `scheduled_date`), UPDATE (`notes`, `performed_at`, `status`) ON `medicita_ips`.`program_controls` TO `enfermera_medicita`@`localhost`
--   GRANT SELECT ON `medicita_ips`.`program_enrollments` TO `enfermera_medicita`@`localhost`
--   GRANT SELECT ON `medicita_ips`.`program_goals` TO `enfermera_medicita`@`localhost`
--   GRANT EXECUTE ON PROCEDURE `medicita_ips`.`sp_inscribir_paciente_cronico` TO `enfermera_medicita`@`localhost`
--   GRANT EXECUTE ON FUNCTION `medicita_ips`.`fn_dias_sin_control` TO `enfermera_medicita`@`localhost`
--   GRANT `rol_enfermeria_cronicos`@`%` TO `enfermera_medicita`@`localhost`
--
-- Lectura: SELECT de tabla completa solo en las 5 tablas del programa;
-- en patients y doctors solo id y nombre; en patient_phones, los teléfonos.
-- Ningún DELETE. UPDATE e INSERT solo en las columnas permitidas.

-- =====================================================================
-- EVIDENCIA 2 · Sesión real como enfermera_medicita (después de ejecutar 01 a 09)
-- Se inició sesión en otra consola con:
--   mysql -u enfermera_medicita -p --default-character-set=utf8mb4 medicita_ips
-- =====================================================================
-- ----- PERMITIDAS -----
-- 1) Ver nombre y teléfono principal de los pacientes con alertas ABIERTAS (sin documento ni correo)
-- enfermera_medicita> SELECT al.id AS alerta, al.alert_type, CONCAT(p.first_name, ' ', p.last_name) AS paciente, pp.phone_number AS telefono FROM program_alerts al LEFT JOIN control_measurements cm ON cm.id = al.measurement_id LEFT JOIN program_controls pc ON pc.id = cm.control_id JOIN program_enrollments pe ON pe.id = COALESCE(al.enrollment_id, pc.enrollment_id) JOIN patients p ON p.id = pe.patient_id LEFT JOIN patient_phones pp ON pp.patient_id = p.id AND pp.is_primary = TRUE WHERE al.status = 'ABIERTA' AND al.alert_type = 'SIN_CONTROL' ORDER BY al.id;
--   +--------+-------------+--------------------------------+------------+
--   | alerta | alert_type  | paciente                       | telefono   |
--   +--------+-------------+--------------------------------+------------+
--   |     33 | SIN_CONTROL | Natalia Cristina Flórez Uribe  | 3107140579 |
--   |     35 | SIN_CONTROL | Diego Alejandro Pinzón Ríos    | 3176428907 |
--   +--------+-------------+--------------------------------+------------+
-- 2) Gestionar la alerta SIN_CONTROL de Diego (estado, fecha y nota)
-- enfermera_medicita> UPDATE program_alerts SET status = 'GESTIONADA', managed_at = '2026-11-30 09:15:00', management_note = 'Se llamó; control reprogramado para el 10 de diciembre' WHERE alert_type = 'SIN_CONTROL' AND enrollment_id = 7 AND status = 'ABIERTA'; SELECT id, status, managed_at, management_note FROM program_alerts WHERE alert_type = 'SIN_CONTROL' AND enrollment_id = 7;
--   +----+------------+---------------------+---------------------------------------------------------+
--   | id | status     | managed_at          | management_note                                         |
--   +----+------------+---------------------+---------------------------------------------------------+
--   | 35 | GESTIONADA | 2026-11-30 09:15:00 | Se llamó; control reprogramado para el 10 de diciembre  |
--   +----+------------+---------------------+---------------------------------------------------------+
-- 3) Programar un control (nace PROGRAMADO por DEFAULT)
-- enfermera_medicita> INSERT INTO program_controls (enrollment_id, scheduled_date, control_type, notes) VALUES (7, '2026-12-10', 'ENFERMERIA', 'Reprogramado por llamada'); SELECT id, enrollment_id, scheduled_date, status FROM program_controls WHERE enrollment_id = 7 ORDER BY scheduled_date;
--   +----+---------------+----------------+------------+
--   | id | enrollment_id | scheduled_date | status     |
--   +----+---------------+----------------+------------+
--   | 19 |             7 | 2026-11-26     | INCUMPLIDO |
--   | 34 |             7 | 2026-12-10     | PROGRAMADO |
--   +----+---------------+----------------+------------+
-- 4) Registrar una medición: el trigger crea la alerta aunque ella no tenga INSERT sobre program_alerts
-- enfermera_medicita> INSERT INTO control_measurements (control_id, indicator, measured_value) VALUES (10, 'COLESTEROL_LDL', 135); SELECT al.id, al.detail, al.status FROM program_alerts al JOIN control_measurements cm ON cm.id = al.measurement_id WHERE cm.control_id = 10 AND cm.indicator = 'COLESTEROL_LDL';
--   +----+---------------------------------------------------------------------------------------+---------+
--   | id | detail                                                                                | status  |
--   +----+---------------------------------------------------------------------------------------+---------+
--   | 36 | COLESTEROL_LDL: valor 135.00 fuera de la meta de HIPERTENSION (mín —, máx 129.00)     | ABIERTA |
--   +----+---------------------------------------------------------------------------------------+---------+
-- 5) Inscribir con el procedimiento y usar la función
-- enfermera_medicita> CALL sp_inscribir_paciente_cronico(11, 'HIPERTENSION', 1, '2026-11-30', 30, @id); SELECT @id AS inscripcion, fn_dias_sin_control(@id, '2026-11-30') AS dias_sin_control;
--   +-------------+------------------+
--   | inscripcion | dias_sin_control |
--   +-------------+------------------+
--   |          15 |                0 |
--   +-------------+------------------+
--
-- ----- DENEGADAS -----
-- 6) Borrar una alerta (1142)
-- enfermera_medicita> DELETE FROM program_alerts WHERE id = 1;
--   ERROR 1142 (42000) at line 1: DELETE command denied to user 'enfermera_medicita'@'localhost' for table 'program_alerts'
-- 7) Cambiar una meta (1142)
-- enfermera_medicita> UPDATE program_goals SET max_value = 150 WHERE program = 'HIPERTENSION' AND indicator = 'PRESION_SISTOLICA';
--   ERROR 1142 (42000) at line 1: UPDATE command denied to user 'enfermera_medicita'@'localhost' for table 'program_goals'
-- 8) Consultar el correo / documento de un paciente (1143, permiso por columnas)
-- enfermera_medicita> SELECT first_name, email FROM patients WHERE id = 1;
--   ERROR 1143 (42000) at line 1: SELECT command denied to user 'enfermera_medicita'@'localhost' for column 'email' in table 'patients'
-- enfermera_medicita> SELECT document_number FROM patients WHERE id = 1;
--   ERROR 1143 (42000) at line 1: SELECT command denied to user 'enfermera_medicita'@'localhost' for column 'document_number' in table 'patients'
-- 9) Insertar una inscripción directamente, sin el procedimiento (1142)
-- enfermera_medicita> INSERT INTO program_enrollments (patient_id, program, doctor_id, enrollment_date, control_interval_days) VALUES (3, 'DIABETES', 10, '2026-11-30', 30);
--   ERROR 1142 (42000) at line 1: INSERT command denied to user 'enfermera_medicita'@'localhost' for table 'program_enrollments'
-- 10) Cambiar la fecha programada de un control (1143: solo status, performed_at y notes)
-- enfermera_medicita> UPDATE program_controls SET scheduled_date = '2026-12-31' WHERE id = 3;
--   ERROR 1143 (42000) at line 1: UPDATE command denied to user 'enfermera_medicita'@'localhost' for column 'scheduled_date' in table 'program_controls'
-- 11) Cambiar el tipo de una alerta (1143: solo status, managed_at y management_note)
-- enfermera_medicita> UPDATE program_alerts SET alert_type = 'SIN_CONTROL' WHERE id = 1;
--   ERROR 1143 (42000) at line 1: UPDATE command denied to user 'enfermera_medicita'@'localhost' for column 'alert_type' in table 'program_alerts'
-- 12) Ver facturación (1142)
-- enfermera_medicita> SELECT * FROM invoices LIMIT 1;
--   ERROR 1142 (42000) at line 1: SELECT command denied to user 'enfermera_medicita'@'localhost' for table 'invoices'
-- 13) Ver otros datos clínicos (1142)
-- enfermera_medicita> SELECT * FROM encounter_diagnoses LIMIT 1;
--   ERROR 1142 (42000) at line 1: SELECT command denied to user 'enfermera_medicita'@'localhost' for table 'encounter_diagnoses'
-- 14) Ejecutar otro procedimiento (1370)
-- enfermera_medicita> CALL sp_facturar_atencion(119, '2026-11-30', @f);
--   ERROR 1370 (42000) at line 1: execute command denied to user 'enfermera_medicita'@'localhost' for routine 'medicita_ips.sp_facturar_atencion'

-- =====================================================================
-- LIMPIEZA (ejecutar solo cuando se quiera retirar el usuario y el rol)
-- =====================================================================
-- DROP USER IF EXISTS 'enfermera_medicita'@'localhost';
-- DROP ROLE IF EXISTS 'rol_enfermeria_cronicos';
