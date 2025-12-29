CREATE OR REPLACE FUNCTION process_trade(
    p_trade_id TEXT, 
    p_buyer_id TEXT, 
    p_seller_id TEXT,
    p_symbol TEXT, 
    p_amount DECIMAL
) 
RETURNS JSON AS $$
DECLARE
    v_avail_cash DECIMAL;
    v_margin DECIMAL;
BEGIN
    -- 1. Calc 10% Margin
    v_margin := p_amount * 0.10;

    -- 2. Lock Buyer
    SELECT (cash_balance - blocked_margin) INTO v_avail_cash
    FROM participants WHERE participant_id = p_buyer_id FOR UPDATE;

    -- 3. Validate
    IF v_avail_cash >= v_margin THEN
        -- Lock Margin
        UPDATE participants SET blocked_margin = blocked_margin + v_margin WHERE participant_id = p_buyer_id;
        
        -- Insert Trade (Status: PENDING_NETTING)
        INSERT INTO trade_ledger (trade_id, buyer_id, seller_id, symbol, amount, margin_required, status)
        VALUES (p_trade_id, p_buyer_id, p_seller_id, p_symbol, p_amount, v_margin, 'PENDING_NETTING');

        -- ✅ FIX: Return correct status string to Frontend
        RETURN json_build_object('status', 'PENDING_NETTING', 'msg', 'Trade Queued. Margin Locked.');
    ELSE
        INSERT INTO trade_ledger (trade_id, buyer_id, seller_id, symbol, amount, margin_required, status)
        VALUES (p_trade_id, p_buyer_id, p_seller_id, p_symbol, p_amount, 0, 'FAILED');

        RETURN json_build_object('status', 'FAILED', 'msg', 'Insufficient Margin.');
    END IF;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION run_netting_cycle() 
RETURNS JSON AS $$
DECLARE
    r RECORD;
    v_net_obligation DECIMAL;
    v_margin_held DECIMAL;
    v_fund_balance DECIMAL;
    v_shortfall DECIMAL;
    v_margin_used DECIMAL := 0;
    v_fund_used DECIMAL := 0;
    v_loss_remaining DECIMAL := 0;
    v_default_summary JSONB := '[]'::JSONB;
    v_released_margin DECIMAL;
BEGIN
    -- Lock Tables
    LOCK TABLE default_fund IN EXCLUSIVE MODE;

    -- Iterate Participants
    FOR r IN SELECT * FROM participants FOR UPDATE
    LOOP
        -- 1. Calculate Net Position
        SELECT COALESCE(SUM(CASE WHEN seller_id = r.participant_id THEN amount ELSE 0 END), 0) -
               COALESCE(SUM(CASE WHEN buyer_id = r.participant_id THEN amount ELSE 0 END), 0)
        INTO v_net_obligation
        FROM trade_ledger 
        WHERE status = 'PENDING_NETTING' 
        AND (buyer_id = r.participant_id OR seller_id = r.participant_id);

        CONTINUE WHEN v_net_obligation IS NULL OR v_net_obligation = 0;

        -- 2. Scenario A: SOLVENT (Happy Path)
        IF v_net_obligation >= 0 OR (r.cash_balance >= ABS(v_net_obligation)) THEN
            
            -- ✅ FIX: Calculate specific margin to release for THESE trades only
            SELECT COALESCE(SUM(margin_required), 0) INTO v_released_margin
            FROM trade_ledger
            WHERE status = 'PENDING_NETTING' AND buyer_id = r.participant_id;

            UPDATE participants 
            SET cash_balance = cash_balance + v_net_obligation,
                blocked_margin = GREATEST(blocked_margin - v_released_margin, 0) -- ✅ Safe Margin Release
            WHERE participant_id = r.participant_id;

            -- ✅ FIX: Update BOTH sides of the trade
            UPDATE trade_ledger 
            SET status = 'SETTLED' 
            WHERE status = 'PENDING_NETTING' 
            AND (buyer_id = r.participant_id OR seller_id = r.participant_id);

        -- 3. Scenario B: DEFAULT (Crisis Path)
        ELSE
            v_shortfall := ABS(v_net_obligation) - r.cash_balance;
            v_margin_held := r.blocked_margin;
            
            -- Waterfall 1: Own Margin
            IF v_margin_held >= v_shortfall THEN
                v_margin_used := v_shortfall;
                v_shortfall := 0;
            ELSE
                v_margin_used := v_margin_held;
                v_shortfall := v_shortfall - v_margin_held;
            END IF;

            -- Waterfall 2: Default Fund
            IF v_shortfall > 0 THEN
                SELECT SUM(contribution) INTO v_fund_balance FROM default_fund;
                
                IF v_fund_balance >= v_shortfall THEN
                    v_fund_used := v_shortfall;
                    v_shortfall := 0;
                    
                    -- ✅ FIX: Prevent negative contributions using GREATEST
                    UPDATE default_fund 
                    SET contribution = GREATEST(contribution - (v_fund_used / (SELECT COUNT(*) FROM default_fund)), 0);
                ELSE
                    v_fund_used := v_fund_balance;
                    v_shortfall := v_shortfall - v_fund_balance;
                    UPDATE default_fund SET contribution = 0;
                END IF;
            END IF;

            v_loss_remaining := v_shortfall;

            -- Liquidate Defaulter
            UPDATE participants 
            SET cash_balance = 0, blocked_margin = 0, status = 'DEFAULTED' 
            WHERE participant_id = r.participant_id;

            INSERT INTO default_events (defaulter_id, shortfall_amount, covered_by_margin, covered_by_fund, uncovered_loss)
            VALUES (r.participant_id, ABS(v_net_obligation), v_margin_used, v_fund_used, v_loss_remaining);

            -- ✅ FIX: Update status for ALL involved trades (Buyer OR Seller side)
            UPDATE trade_ledger 
            SET status = CASE 
                            WHEN v_loss_remaining > 0 THEN 'PARTIAL_SETTLED'
                            ELSE 'SETTLED'
                         END
            WHERE status = 'PENDING_NETTING' 
            AND (buyer_id = r.participant_id OR seller_id = r.participant_id);

            v_default_summary := v_default_summary || jsonb_build_object(
                'defaulter', r.participant_id,
                'loss', v_loss_remaining
            );
        END IF;
    END LOOP;

    RETURN json_build_object('status', 'COMPLETE', 'defaults', v_default_summary);
END;
$$ LANGUAGE plpgsql;
