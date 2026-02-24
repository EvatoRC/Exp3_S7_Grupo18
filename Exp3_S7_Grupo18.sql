==============================================================*/
CREATE OR REPLACE FUNCTION FN_OBTENER_ESPECIALIDAD (
    p_esp_id NUMBER
) RETURN VARCHAR2
IS
    v_nombre ESPECIALIDAD.nombre%TYPE;
BEGIN
    SELECT nombre
    INTO v_nombre
    FROM ESPECIALIDAD
    WHERE esp_id = p_esp_id;

    RETURN v_nombre;

EXCEPTION
    WHEN NO_DATA_FOUND THEN
        -- Retorno descriptivo para no silenciar el error en los reportes
        RETURN 'ESPECIALIDAD NO ENCONTRADA';
END;
/
/*==============================================================
    2. PACKAGE ESPECIFICACIÓN
==============================================================*/
CREATE OR REPLACE PACKAGE PKG_MOROSIDAD IS

    -- Variables públicas solicitadas
    v_valor_multa      NUMBER;
    v_valor_descuento  NUMBER;

    -- Función pública solicitada
    FUNCTION fn_obtiene_descuento (p_edad NUMBER) RETURN NUMBER;

END PKG_MOROSIDAD;
/

/*==============================================================
    3. PACKAGE BODY
==============================================================*/
CREATE OR REPLACE PACKAGE BODY PKG_MOROSIDAD IS

    FUNCTION fn_obtiene_descuento (p_edad NUMBER) RETURN NUMBER
    IS
        v_porcentaje NUMBER := 0;
    BEGIN
        -- Validar si el paciente califica para el descuento
        IF p_edad > 70 THEN
            SELECT porcentaje_descto
            INTO v_porcentaje
            FROM PORC_DESCTO_3RA_EDAD
            WHERE p_edad BETWEEN anno_ini AND anno_ter;
        ELSE
            v_porcentaje := 0;
        END IF;

        -- La función se limita a retornar el valor (Sin efectos secundarios)
        RETURN v_porcentaje;

    EXCEPTION
        WHEN NO_DATA_FOUND THEN
            RETURN 0;
    END fn_obtiene_descuento;

END PKG_MOROSIDAD;
/

/*==============================================================
    4. TRIGGER
==============================================================*/
CREATE OR REPLACE TRIGGER TRG_VALIDA_PAGO
BEFORE INSERT OR UPDATE ON PAGO_ATENCION
FOR EACH ROW
BEGIN
    -- Validar que la fecha de pago no sea anterior a la de vencimiento
    IF :NEW.fecha_pago < :NEW.fecha_venc_pago THEN
        RAISE_APPLICATION_ERROR(-20001, 'ERROR: Fecha de pago no puede ser menor a fecha vencimiento');
    END IF;
END;
/

/*==============================================================
    5. PROCEDIMIENTO PRINCIPAL
==============================================================*/
CREATE OR REPLACE PROCEDURE PRC_GENERA_PAGO_MOROSO
IS
    -- Obtener dinámicamente el año anterior
    v_anio NUMBER := EXTRACT(YEAR FROM SYSDATE) - 1;

    -- Cursor con los JOINS extraídos del anexo
    CURSOR c_morosos IS
        SELECT a.ate_id,
               a.fecha_atencion,
               pa.fecha_venc_pago,
               pa.fecha_pago,
               a.costo,
               p.pac_run,
               p.dv_run,
               -- Concatenar nombre según formato solicitado (Nombre(s) Apellido(s))
               p.pnombre || ' ' || p.snombre || ' ' || p.apaterno || ' ' || p.amaterno AS nombre_paciente,
               p.fecha_nacimiento,
               m.esp_id
        FROM ATENCION a
        JOIN PAGO_ATENCION pa ON a.ate_id = pa.ate_id
        JOIN PACIENTE p ON a.pac_run = p.pac_run
        JOIN MEDICO m ON a.med_run = m.med_run
        WHERE EXTRACT(YEAR FROM pa.fecha_pago) = v_anio
          AND pa.fecha_pago > pa.fecha_venc_pago;

    -- VARRAY para las multas por especialidad (índice mapeado por esp_id / 100)
    TYPE t_multas IS VARRAY(9) OF NUMBER;
    v_multas t_multas := t_multas(
        1300, -- 1: Traumatologia (100)
        2000, -- 2: Gastroenterologia (200)
        1700, -- 3: Neurologia (300)
        1100, -- 4: Geriatria (400)
        1900, -- 5: Oftalmologia (500)
        1700, -- 6: Pediatria (600)
        1200, -- 7: Medicina General (700)
        2000, -- 8: Ginecologia (800)
        2300  -- 9: Dermatologia (900)
    );

    v_dias           NUMBER;
    v_multa_total    NUMBER;
    v_edad           NUMBER;
    v_observacion    VARCHAR2(300);
    v_indice         NUMBER;

BEGIN
    -- Truncar tabla de destino antes de poblarla
    EXECUTE IMMEDIATE 'TRUNCATE TABLE PAGO_MOROSO';

    FOR r IN c_morosos LOOP
        -- 1. Calcular días de morosidad
        v_dias := r.fecha_pago - r.fecha_venc_pago;

        -- 2. Obtener multa desde VARRAY y guardarla en variable pública
        v_indice := r.esp_id / 100;
        
        -- Validar que el índice no desborde el arreglo (Buena Práctica)
        IF v_indice BETWEEN 1 AND 9 THEN
            PKG_MOROSIDAD.v_valor_multa := v_multas(v_indice);
        ELSE
            PKG_MOROSIDAD.v_valor_multa := 0; -- Valor seguro
        END IF;

        -- Cálculo inicial de la multa
        v_multa_total := v_dias * PKG_MOROSIDAD.v_valor_multa;

        -- 3. Calcular edad del paciente al momento de la atención
        v_edad := FLOOR(MONTHS_BETWEEN(r.fecha_atencion, r.fecha_nacimiento) / 12);
        
        v_observacion := NULL;
        PKG_MOROSIDAD.v_valor_descuento := 0; -- Reiniciar variable en cada ciclo

        -- 4. Aplicar descuento de tercera edad utilizando package
        IF v_edad > 70 THEN
            -- Asignamos retorno de función a la variable pública
            PKG_MOROSIDAD.v_valor_descuento := PKG_MOROSIDAD.fn_obtiene_descuento(v_edad);
            
            -- Recalcular multa aplicando el descuento de la variable pública
            v_multa_total := v_multa_total - (v_multa_total * PKG_MOROSIDAD.v_valor_descuento / 100);
            
            v_observacion := 'Paciente tenía ' || v_edad || ' años a la fecha de atención. Se aplicó descuento paciente mayor a 70 años';
        END IF;

        -- 5. Insertar resultado final a la tabla respetando nombres de columnas
        INSERT INTO PAGO_MOROSO (
            pac_run,
            pac_dv_run,
            pac_nombre,
            ate_id,
            fecha_venc_pago,
            fecha_pago,
            dias_morosidad,
            especialidad_atencion,
            costo_atencion,
            monto_multa,
            observacion
        ) VALUES (
            r.pac_run,
            r.dv_run,
            r.nombre_paciente,
            r.ate_id,
            r.fecha_venc_pago,
            r.fecha_pago,
            v_dias,
            FN_OBTENER_ESPECIALIDAD(r.esp_id),
            r.costo,
            ROUND(v_multa_total),
            v_observacion
        );
    END LOOP;

    COMMIT;
END;
/

/*==============================================================
    6. EJECUCIÓN DEL PROCESO
==============================================================*/
BEGIN
    PRC_GENERA_PAGO_MOROSO;
END;
/

/*==============================================================
    7. CONSULTA FINAL
==============================================================*/
SELECT pm.*
FROM PAGO_MOROSO pm
JOIN PACIENTE p ON pm.pac_run = p.pac_run
ORDER BY pm.fecha_venc_pago ASC, 
         p.apaterno ASC;
