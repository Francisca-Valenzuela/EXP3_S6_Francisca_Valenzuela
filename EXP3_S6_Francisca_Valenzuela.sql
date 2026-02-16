SET SERVEROUTPUT ON;

/* =========================================================================
   PASO 0: LIMPIEZA DE AMBIENTE
   Objetivo: Reiniciar las tablas de destino para una prueba limpia.
========================================================================= */
TRUNCATE TABLE GASTO_COMUN_PAGO_CERO;
UPDATE GASTO_COMUN SET multa_gc = 0;
COMMIT;

/* =========================================================================
   PASO 1: PROCEDIMIENTO DE GUARDADO (CON MANEJO DE ERRORES)
   1. Incluye parámetro p_multa 
   2. Maneja excepción DUP_VAL_ON_INDEX 
========================================================================= */
CREATE OR REPLACE PROCEDURE PRC_GRABA_DEUDOR_PAGO_CERO (
    p_anno_mes  IN NUMBER,
    p_id_edif   IN NUMBER,
    p_nom_edif  IN VARCHAR2,
    p_run_adm   IN VARCHAR2,
    p_nom_adm   IN VARCHAR2,
    p_nro_depto IN NUMBER,
    p_run_resp  IN VARCHAR2,
    p_nom_resp  IN VARCHAR2,
    p_obs       IN VARCHAR2,
    p_multa     IN NUMBER -- Parámetro obligatorio para la columna NOT NULL
) IS
BEGIN
    INSERT INTO GASTO_COMUN_PAGO_CERO (
        ANNO_MES_PCGC, 
        ID_EDIF, 
        NOMBRE_EDIF, 
        RUN_ADMINISTRADOR, 
        NOMBRE_ADMNISTRADOR, 
        NRO_DEPTO, 
        RUN_RESPONSABLE_PAGO_GC, 
        NOMBRE_RESPONSABLE_PAGO_GC, 
        OBSERVACION,
        VALOR_MULTA_PAGO_CERO
    ) VALUES (
        p_anno_mes, 
        p_id_edif, 
        p_nom_edif, 
        p_run_adm, 
        p_nom_adm, 
        p_nro_depto, 
        p_run_resp, 
        p_nom_resp, 
        p_obs,
        p_multa
    );
EXCEPTION
    WHEN DUP_VAL_ON_INDEX THEN
        -- Controlamos si intentamos insertar un registro duplicado
        DBMS_OUTPUT.PUT_LINE('Alerta: El depto ' || p_nro_depto || ' ya fue procesado para este periodo. Se omite inserción.');
    WHEN OTHERS THEN
        -- Cualquier otro error técnico
        DBMS_OUTPUT.PUT_LINE('Error en PRC_GRABA_DEUDOR: ' || SQLERRM);
END PRC_GRABA_DEUDOR_PAGO_CERO;
/

/* =========================================================================
   PASO 2: PROCEDIMIENTO PRINCIPAL 
   1. Recibe p_fecha_corte 
   2. Cursor con LEFT JOIN 
   3. Elimina SELECTs dentro del LOOP 
========================================================================= */
CREATE OR REPLACE PROCEDURE PRC_PROCESA_GASTOS_COMUNES_DEUDA (
    p_v_uf        IN NUMBER,
    p_fecha_corte IN DATE
) IS
    -- Variables de lógica de negocio
    v_multa             NUMBER(10);
    v_observacion       VARCHAR2(200);
    
    -- Variables para cálculo dinámico de periodos
    v_periodo_actual    NUMBER(6);
    v_periodo_anterior  NUMBER(6);
    v_periodo_tras_ant  NUMBER(6);
    
    -- CURSOR:
    -- Recupera los datos del periodo actual y verifica "en una sola pasada"
    -- si existen pagos en los meses anteriores usando LEFT JOIN.
    CURSOR c_deudores (p_per_act NUMBER, p_per_ant NUMBER, p_per_tras_ant NUMBER) IS
        SELECT gc.anno_mes_pcgc, 
               e.id_edif, 
               e.nombre_edif, 
               adm.numrun_adm || '-' || adm.dvrun_adm AS run_adm,
               TRIM(adm.pnombre_adm || ' ' || adm.snombre_adm || ' ' || adm.appaterno_adm || ' ' || adm.apmaterno_adm) AS nom_adm,
               gc.nro_depto, 
               resp.numrun_rpgc || '-' || resp.dvrun_rpgc AS run_resp,
               TRIM(resp.pnombre_rpgc || ' ' || resp.snombre_rpgc || ' ' || resp.appaterno_rpgc || ' ' || resp.apmaterno_rpgc) AS nom_resp,
               gc.fecha_pago_gc,
               -- Banderas de Pago: Si el ID es nulo, significa que no encontró pago en la tabla PAGO_GASTO_COMUN
               NVL(pago_ant.id_edif, 0) AS existe_pago_ant,
               NVL(pago_tras.id_edif, 0) AS existe_pago_tras
        FROM GASTO_COMUN gc
        JOIN EDIFICIO e ON gc.id_edif = e.id_edif
        JOIN ADMINISTRADOR adm ON e.numrun_adm = adm.numrun_adm
        JOIN RESPONSABLE_PAGO_GASTO_COMUN resp ON gc.numrun_rpgc = resp.numrun_rpgc
        -- JOIN 1: Verifica si pagó el mes anterior
        LEFT JOIN PAGO_GASTO_COMUN pago_ant 
            ON gc.id_edif = pago_ant.id_edif 
            AND gc.nro_depto = pago_ant.nro_depto 
            AND pago_ant.anno_mes_pcgc = p_per_ant
        -- JOIN 2: Verifica si pagó el mes tras-anterior
        LEFT JOIN PAGO_GASTO_COMUN pago_tras 
            ON gc.id_edif = pago_tras.id_edif 
            AND gc.nro_depto = pago_tras.nro_depto 
            AND pago_tras.anno_mes_pcgc = p_per_tras_ant
        WHERE gc.anno_mes_pcgc = p_per_act
        ORDER BY e.nombre_edif ASC, gc.nro_depto ASC;

BEGIN
    -- 1. Definición de Periodos basada en el parámetro de entrada
    v_periodo_actual    := TO_NUMBER(TO_CHAR(p_fecha_corte, 'YYYYMM'));
    v_periodo_anterior  := TO_NUMBER(TO_CHAR(ADD_MONTHS(p_fecha_corte, -1), 'YYYYMM'));
    v_periodo_tras_ant  := TO_NUMBER(TO_CHAR(ADD_MONTHS(p_fecha_corte, -2), 'YYYYMM'));

    DBMS_OUTPUT.PUT_LINE('=== INICIO PROCESO DE MULTAS ===');
    DBMS_OUTPUT.PUT_LINE('Periodo Proceso: ' || v_periodo_actual);
    DBMS_OUTPUT.PUT_LINE('Analizando deuda de: ' || v_periodo_anterior || ' y ' || v_periodo_tras_ant);

    -- 2. Iteración sobre el cursor 
    FOR r IN c_deudores(v_periodo_actual, v_periodo_anterior, v_periodo_tras_ant) LOOP
        
        -- Verificar si NO pagó el mes anterior (Si existe_pago_ant es 0, es deudor)
        IF r.existe_pago_ant = 0 THEN
            
            -- Lógica anidada para determinar monto de multa
            IF r.existe_pago_tras = 0 THEN
                -- Debe mes anterior Y tras-anterior (2 meses o más)
                v_multa := p_v_uf * 4;
                v_observacion := 'Se realizará el corte del combustible y agua a contar del ' || TO_CHAR(r.fecha_pago_gc, 'DD/MM/YYYY');
            ELSE
                -- Solo debe mes anterior
                v_multa := p_v_uf * 2;
                v_observacion := 'Se realizará el corte del combustible y agua';
            END IF;

            -- Llamada al procedimiento hijo para persistir en tabla histórica
            PRC_GRABA_DEUDOR_PAGO_CERO(
                r.anno_mes_pcgc, 
                r.id_edif, 
                r.nombre_edif, 
                r.run_adm, 
                r.nom_adm, 
                r.nro_depto, 
                r.run_resp, 
                r.nom_resp, 
                v_observacion,
                v_multa
            );

            -- Actualizar la multa en la tabla operativa GASTO_COMUN
            UPDATE GASTO_COMUN
            SET multa_gc = v_multa
            WHERE anno_mes_pcgc = r.anno_mes_pcgc
              AND id_edif = r.id_edif
              AND nro_depto = r.nro_depto;
              
        END IF; -- Fin lógica deudor
    END LOOP;

    COMMIT; -- Confirmar transacción al finalizar todo el lote
    DBMS_OUTPUT.PUT_LINE('=== PROCESO FINALIZADO EXITOSAMENTE ===');

EXCEPTION
    WHEN OTHERS THEN
        ROLLBACK; -- Revertir cambios ante error inesperado
        DBMS_OUTPUT.PUT_LINE('Error Crítico en PRC_PROCESA: ' || SQLERRM);
END PRC_PROCESA_GASTOS_COMUNES_DEUDA;
/

/* =========================================================================
   PASO 3: BLOQUE ANÓNIMO DE EJECUCIÓN (SIMULACIÓN)
   Objetivo: Simular que estamos en Mayo del año actual,
   pero pasando la fecha como parámetro externo.
========================================================================= */
DECLARE
    v_fecha_simulada DATE;
    v_valor_uf       NUMBER := 29509; -- Valor UF del caso
BEGIN

    -- Construimos dinámicamente el 01/05 del año del sistema
    v_fecha_simulada := TO_DATE('01/05/' || TO_CHAR(SYSDATE, 'YYYY'), 'DD/MM/YYYY');
    
    -- Ejecutamos el procedimiento pasando la fecha
    PRC_PROCESA_GASTOS_COMUNES_DEUDA(v_valor_uf, v_fecha_simulada);
END;
/

/* =========================================================================
   PASO 4: VALIDACIÓN DE RESULTADOS
========================================================================= */
-- VALIDACIÓN TABLA Tabla GASTO_COMUN_PAGO_CERO
-- Detalle de deudores con fecha de corte de servicios

SELECT 
    ANNO_MES_PCGC,
    ID_EDIF,
    NOMBRE_EDIF,
    RUN_ADMINISTRADOR, 
    NOMBRE_ADMNISTRADOR,
    NRO_DEPTO,
    RUN_RESPONSABLE_PAGO_GC,
    NOMBRE_RESPONSABLE_PAGO_GC,    
    OBSERVACION
FROM GASTO_COMUN_PAGO_CERO 
ORDER BY NOMBRE_EDIF, NRO_DEPTO;

--  VALIDACIÓN TABLA GASTO_COMUN
--  Multas de gastos comunes
SELECT 
    ANNO_MES_PCGC,
    ID_EDIF,
    NRO_DEPTO, 
    FECHA_DESDE_GC,
    FECHA_HASTA_GC,
    MULTA_GC
FROM GASTO_COMUN 
WHERE multa_gc > 0
ORDER BY id_edif, nro_depto;


